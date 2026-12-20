import Darwin
import Foundation
@testable import NeonInkCore
import os
import XCTest

final class MCPFeedbackServiceTests: XCTestCase {
    // MARK: - Test Harness & Helpers

    private struct AbortBeforePersistError: Error, Equatable, Sendable {}

    private func makeTempDirectory(prefix: String = "MCPFeedbackServiceTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> String {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(text.utf8)
        try data.write(to: fileURL, options: .atomic)
        return DocumentRevisionHasher.sha256Hex(data: data)
    }

    private func saveLibraries(_ libraries: [LibraryRecord], to stateURL: URL) throws {
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(libraries: libraries))
    }

    private func makeLibrary(
        id: UUID = UUID(),
        displayName: String,
        root: URL,
        exclusions: [String] = LibraryRecord.defaultExclusions
    ) -> LibraryRecord {
        LibraryRecord(
            id: id,
            displayName: displayName,
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: root).path,
            exclusions: exclusions
        )
    }

    private func makeAnchor(
        quote: String = "How do we roll back if the migration fails?",
        prefix: String = "PRIVATE_PREFIX_CONTEXT ",
        suffix: String = " PRIVATE_SUFFIX_CONTEXT",
        anchoredRevision: String,
        surface: AnchorSurfaceKind = .renderedMarkdown
    ) -> TextQuoteAnchor {
        TextQuoteAnchor(
            quote: quote,
            prefix: prefix,
            suffix: suffix,
            anchoredRevision: anchoredRevision,
            surface: surface,
            utf16Range: NSRange(location: prefix.utf16.count, length: quote.utf16.count)
        )
    }

    @discardableResult
    private func seedThread(
        in store: SharedCommentStore,
        libraryID: UUID,
        relativePath: String,
        quote: String = "How do we roll back if the migration fails?",
        anchoredRevision: String,
        surface: AnchorSurfaceKind = .renderedMarkdown,
        initialBody: String = "Please add explicit rollback steps.",
        createdAt: Date = Date(timeIntervalSince1970: 1_750_000_000),
        extraReplies: [(body: String, author: SharedCommentAuthor, createdAt: Date)] = [],
        isResolved: Bool = false
    ) async throws -> SharedCommentThread {
        let docID = DocumentID(libraryID: libraryID, relativePath: relativePath)
        let anchor = makeAnchor(quote: quote, anchoredRevision: anchoredRevision, surface: surface)
        var thread = try await store.startThread(
            documentID: docID,
            anchor: anchor,
            body: initialBody,
            createdAt: createdAt
        )
        for reply in extraReplies {
            thread = try await store.reply(
                documentID: docID,
                threadID: thread.id,
                body: reply.body,
                author: reply.author,
                createdAt: reply.createdAt
            )
        }
        if isResolved {
            let resolvedAt = extraReplies.last?.createdAt.addingTimeInterval(1)
                ?? createdAt.addingTimeInterval(1)
            thread = try await store.resolveThread(
                documentID: docID,
                threadID: thread.id,
                resolvedAt: resolvedAt
            )
        }
        return thread
    }

    private func acquireExclusiveLock(at lockFileURL: URL) throws -> Int32 {
        while true {
            let fd = Darwin.open(
                lockFileURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK,
                mode_t(0o600)
            )
            if fd >= 0 {
                return fd
            }
            if errno == EINTR {
                continue
            }
            XCTFail("Failed to acquire exclusive lock on \(lockFileURL.path): errno=\(errno)")
            throw POSIXError(.EIO)
        }
    }

    private static func isExclusivelyLockedByAnotherDescriptor(_ lockFileURL: URL) -> Bool {
        let probeFD = Darwin.open(
            lockFileURL.path,
            O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK
        )
        if probeFD >= 0 {
            _ = Darwin.close(probeFD)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    private func assertNoLeak(
        _ error: Error,
        forbiddenSubstrings: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let descriptions: [String]
        if let feedbackError = error as? MCPFeedbackError {
            descriptions = [
                feedbackError.localizedDescription,
                feedbackError.toolExecutionError.message
            ]
        } else {
            descriptions = [error.localizedDescription]
        }
        for description in descriptions {
            for forbidden in forbiddenSubstrings where !forbidden.isEmpty {
                XCTAssertFalse(
                    description.contains(forbidden),
                    "Error leaked forbidden string '\(forbidden)': \(description)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. Wire DTOs & Strict Privacy Key Allow-List

    func testWireDTORoundTripAndStrictPrivacyKeyAllowList() throws {
        let libraryID = UUID()
        let threadID = UUID()
        let messageID = UUID()
        let replyID = UUID()
        let rev = String(repeating: "a", count: 64)
        let createdAt = Date(timeIntervalSince1970: 1_750_000_123)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // Request round-trip with defaults when optional fields are omitted.
        let minimalGetJSON = Data("""
        {"library_id":"\(libraryID.uuidString.uppercased())","path":"plans/migration.md"}
        """.utf8)
        let decodedGetReq = try decoder.decode(MCPGetCommentsRequest.self, from: minimalGetJSON)
        XCTAssertEqual(decodedGetReq.libraryID, libraryID)
        XCTAssertEqual(decodedGetReq.path, "plans/migration.md")
        XCTAssertTrue(decodedGetReq.includeResolved)
        XCTAssertEqual(decodedGetReq.limit, MCPFeedbackLimits.default.defaultThreadsLimit)
        XCTAssertEqual(decodedGetReq.offset, 0)
        XCTAssertNil(decodedGetReq.maxMessagesPerThread)

        let replyReq = MCPReplyToCommentRequest(
            libraryID: libraryID,
            path: "plans/migration.md",
            expectedRevision: rev,
            threadID: threadID,
            body: "Added rollback steps in section 3."
        )
        let replyReqData = try encoder.encode(replyReq)
        let replyReqObj = try XCTUnwrap(JSONSerialization.jsonObject(with: replyReqData) as? [String: Any])
        XCTAssertEqual(
            Set(replyReqObj.keys),
            Set(["library_id", "path", "expected_revision", "thread_id", "body"])
        )
        XCTAssertEqual(replyReqObj["library_id"] as? String, libraryID.uuidString.lowercased())
        XCTAssertEqual(replyReqObj["thread_id"] as? String, threadID.uuidString.lowercased())
        XCTAssertEqual(try decoder.decode(MCPReplyToCommentRequest.self, from: replyReqData), replyReq)

        // Response strict key allow-list: zero private notes, anchor prefix/suffix/context,
        // drafts, approvals, or local filesystem paths.
        let message = MCPFeedbackMessage(
            messageID: messageID,
            author: .human,
            body: "How do we roll back?",
            createdAt: createdAt
        )
        let thread = MCPFeedbackThread(
            threadID: threadID,
            anchor: MCPFeedbackAnchor(quote: "Rollout steps", anchoredRevision: rev),
            isResolved: false,
            messages: [message],
            messageCount: 1,
            messagesTruncated: false
        )
        let getResponse = MCPGetCommentsResponse(
            libraryID: libraryID,
            path: "plans/migration.md",
            format: .markdown,
            revision: rev,
            threads: [thread],
            totalCount: 1,
            limit: 50,
            offset: 0,
            hasMore: false,
            truncated: false
        )
        let getRespData = try encoder.encode(getResponse)
        XCTAssertEqual(try decoder.decode(MCPGetCommentsResponse.self, from: getRespData), getResponse)

        let getRespObj = try XCTUnwrap(JSONSerialization.jsonObject(with: getRespData) as? [String: Any])
        XCTAssertEqual(
            Set(getRespObj.keys),
            Set(["library_id", "path", "format", "revision", "threads", "total_count", "limit", "offset", "has_more", "truncated"])
        )
        XCTAssertEqual(getRespObj["library_id"] as? String, libraryID.uuidString.lowercased())

        let threadsArr = try XCTUnwrap(getRespObj["threads"] as? [[String: Any]])
        let threadObj = try XCTUnwrap(threadsArr.first)
        XCTAssertEqual(
            Set(threadObj.keys),
            Set(["thread_id", "anchor", "is_resolved", "messages", "message_count", "messages_truncated"])
        )
        XCTAssertEqual(threadObj["thread_id"] as? String, threadID.uuidString.lowercased())

        let anchorObj = try XCTUnwrap(threadObj["anchor"] as? [String: Any])
        XCTAssertEqual(Set(anchorObj.keys), Set(["quote", "anchored_revision"]))

        let messagesArr = try XCTUnwrap(threadObj["messages"] as? [[String: Any]])
        let msgObj = try XCTUnwrap(messagesArr.first)
        XCTAssertEqual(Set(msgObj.keys), Set(["message_id", "author", "body", "created_at"]))
        XCTAssertEqual(msgObj["message_id"] as? String, messageID.uuidString.lowercased())
        XCTAssertEqual(msgObj["author"] as? String, "human")

        let replyMsg = MCPFeedbackMessage(
            messageID: replyID,
            author: .agent,
            body: "Rollback documented.",
            createdAt: createdAt
        )
        let replyResp = MCPReplyToCommentResponse(
            libraryID: libraryID,
            path: "plans/migration.md",
            format: .markdown,
            revision: rev,
            thread: thread,
            reply: replyMsg
        )
        let replyRespData = try encoder.encode(replyResp)
        XCTAssertEqual(try decoder.decode(MCPReplyToCommentResponse.self, from: replyRespData), replyResp)
        let replyRespObj = try XCTUnwrap(JSONSerialization.jsonObject(with: replyRespData) as? [String: Any])
        XCTAssertEqual(
            Set(replyRespObj.keys),
            Set(["library_id", "path", "format", "revision", "thread", "reply"])
        )
    }

    // MARK: - 2. Scoped Privacy & Same-Filename Isolation (Including PrivateNoteStore Isolation)

    func testScopedPrivacyAcrossSameFilenameInDifferentLibrariesAndFolders() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackScope")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libARoot = workspace.appendingPathComponent("ProjectA", isDirectory: true)
        let libBRoot = workspace.appendingPathComponent("ProjectB", isDirectory: true)
        let privateRoot = workspace.appendingPathComponent("PrivateDiary", isDirectory: true)

        let revARoot = try writeUTF8("# Project A\n\nAlpha rollout.\n", to: "README.md", in: libARoot)
        let revASub = try writeUTF8("# Project A Sub\n\nSub rollout.\n", to: "sub/README.md", in: libARoot)
        let revAHTML = try writeUTF8("<html><body><h1>Benchmark</h1></body></html>", to: "reports/bench.html", in: libARoot)
        let revBRoot = try writeUTF8("# Project B\n\nBeta rollout.\n", to: "README.md", in: libBRoot)
        let revPrivate = try writeUTF8("# Private\n\nPersonal diary.\n", to: "README.md", in: privateRoot)

        let libA = makeLibrary(displayName: "Project A", root: libARoot)
        let libB = makeLibrary(displayName: "Project B", root: libBRoot)
        let privateLib = makeLibrary(displayName: "Top Secret Diary", root: privateRoot)
        try saveLibraries([libA, libB, privateLib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readOnly, for: libA.id)
        try accessStore.setAccessLevel(.readWrite, for: libB.id)
        // privateLib intentionally remains `.off`.

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let privateNoteStore = PrivateNoteStore(stateURL: stateURL)

        let threadARoot = try await seedThread(
            in: commentStore,
            libraryID: libA.id,
            relativePath: "README.md",
            quote: "Alpha rollout.",
            anchoredRevision: revARoot
        )
        let threadASub = try await seedThread(
            in: commentStore,
            libraryID: libA.id,
            relativePath: "sub/README.md",
            quote: "Sub rollout.",
            anchoredRevision: revASub
        )
        let threadAHTML = try await seedThread(
            in: commentStore,
            libraryID: libA.id,
            relativePath: "reports/bench.html",
            quote: "Benchmark",
            anchoredRevision: revAHTML,
            surface: .htmlVisibleText
        )
        let threadBRoot = try await seedThread(
            in: commentStore,
            libraryID: libB.id,
            relativePath: "README.md",
            quote: "Beta rollout.",
            anchoredRevision: revBRoot
        )
        _ = try await seedThread(
            in: commentStore,
            libraryID: privateLib.id,
            relativePath: "README.md",
            quote: "Private highlight never shared",
            anchoredRevision: revPrivate
        )

        // Seed human-only private notes on both read-only and read-write documents.
        let secretPrivateNoteBody = "SUPER_SECRET_PRIVATE_HUMAN_NOTE_DO_NOT_EXPOSE"
        _ = try await privateNoteStore.createNote(
            documentID: DocumentID(libraryID: libA.id, relativePath: "README.md"),
            anchor: makeAnchor(quote: "Alpha rollout.", anchoredRevision: revARoot),
            body: secretPrivateNoteBody
        )
        _ = try await privateNoteStore.createNote(
            documentID: DocumentID(libraryID: libB.id, relativePath: "README.md"),
            anchor: makeAnchor(quote: "Beta rollout.", anchoredRevision: revBRoot),
            body: secretPrivateNoteBody
        )

        let service = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)

        // libA README.md returns ONLY threadARoot (never sub/README.md, libB/README.md, privateLib,
        // private notes, or anchor prefix/suffix context).
        let respA = try await service.getComments(
            MCPGetCommentsRequest(libraryID: libA.id, path: "README.md")
        )
        XCTAssertEqual(respA.libraryID, libA.id)
        XCTAssertEqual(respA.path, "README.md")
        XCTAssertEqual(respA.format, .markdown)
        XCTAssertEqual(respA.revision, revARoot)
        XCTAssertEqual(respA.totalCount, 1)
        XCTAssertEqual(respA.threads.map(\.threadID), [threadARoot.id])
        XCTAssertEqual(respA.threads.first?.anchor.quote, "Alpha rollout.")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let respAJSON = String(decoding: try encoder.encode(respA), as: UTF8.self)
        XCTAssertFalse(respAJSON.contains(secretPrivateNoteBody))
        XCTAssertFalse(respAJSON.contains("PRIVATE_PREFIX_CONTEXT"))
        XCTAssertFalse(respAJSON.contains("PRIVATE_SUFFIX_CONTEXT"))
        XCTAssertFalse(respAJSON.contains(workspace.path))

        // libA sub/README.md returns ONLY threadASub.
        let respASub = try await service.getComments(
            MCPGetCommentsRequest(libraryID: libA.id, path: "sub/README.md")
        )
        XCTAssertEqual(respASub.path, "sub/README.md")
        XCTAssertEqual(respASub.threads.map(\.threadID), [threadASub.id])

        // HTML report comments work with `.html` format.
        let respAHTML = try await service.getComments(
            MCPGetCommentsRequest(libraryID: libA.id, path: "reports/bench.html")
        )
        XCTAssertEqual(respAHTML.format, .html)
        XCTAssertEqual(respAHTML.revision, revAHTML)
        XCTAssertEqual(respAHTML.threads.map(\.threadID), [threadAHTML.id])

        // libB README.md (even with .readWrite access!) returns ONLY threadBRoot and zero private notes.
        let respB = try await service.getComments(
            MCPGetCommentsRequest(libraryID: libB.id, path: "README.md")
        )
        XCTAssertEqual(respB.libraryID, libB.id)
        XCTAssertEqual(respB.revision, revBRoot)
        XCTAssertEqual(respB.threads.map(\.threadID), [threadBRoot.id])
        let respBJSON = String(decoding: try encoder.encode(respB), as: UTF8.self)
        XCTAssertFalse(respBJSON.contains(secretPrivateNoteBody))
        XCTAssertFalse(respBJSON.contains("PRIVATE_PREFIX_CONTEXT"))
        XCTAssertFalse(respBJSON.contains("PRIVATE_SUFFIX_CONTEXT"))

        // Private library with identical filename fails closed with accessDenied.
        do {
            _ = try await service.getComments(
                MCPGetCommentsRequest(libraryID: privateLib.id, path: "README.md")
            )
            XCTFail("Expected accessDenied for private library")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            XCTAssertEqual(error.code, .accessDenied)
            assertNoLeak(error, forbiddenSubstrings: [workspace.path, privateRoot.path, privateLib.displayName])
        }
    }

    // MARK: - 3. Bounded Pagination, Filtering & UTF-8 Truncation

    func testPaginationResolutionFilterAndBoundedMessagesAndText() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackPaging")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Shared", isDirectory: true)
        let rev = try writeUTF8("# Plan\n\nBody.\n", to: "plan.md", in: libRoot)

        let lib = makeLibrary(displayName: "Shared", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readOnly, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)

        // Seed out of chronological order to verify deterministic ordering.
        let t3 = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            quote: "Second open passage",
            anchoredRevision: rev,
            initialBody: "Check latency budget",
            createdAt: Date(timeIntervalSince1970: 300),
            isResolved: false
        )
        let t2 = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            quote: "Resolved passage",
            anchoredRevision: rev,
            initialBody: "Already fixed",
            createdAt: Date(timeIntervalSince1970: 200),
            isResolved: true
        )
        let t1 = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            quote: String(repeating: "é", count: 80), // 160 UTF-8 bytes
            anchoredRevision: rev,
            initialBody: "First question",
            createdAt: Date(timeIntervalSince1970: 100),
            extraReplies: [
                (body: "First answer", author: .agent, createdAt: Date(timeIntervalSince1970: 101)),
                (body: String(repeating: "x", count: 120), author: .human, createdAt: Date(timeIntervalSince1970: 102))
            ],
            isResolved: false
        )

        let limits = MCPFeedbackLimits(
            defaultThreadsLimit: 2,
            maxThreadsLimit: 5,
            defaultMessagesPerThread: 2,
            maxMessagesPerThread: 4,
            maxQuoteBytes: 64,
            maxMessageBodyBytes: 64
        )
        let service = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: limits
        )

        // Page 1 of all threads (limit 2, offset 0).
        let page1 = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", includeResolved: true, limit: 2, offset: 0)
        )
        XCTAssertEqual(page1.totalCount, 3)
        XCTAssertTrue(page1.hasMore)
        XCTAssertTrue(page1.truncated)
        XCTAssertEqual(page1.threads.map(\.threadID), [t1.id, t2.id])

        // t1 quote and message list/body are bounded cleanly without splitting UTF-8 scalars.
        let firstThread = try XCTUnwrap(page1.threads.first)
        XCTAssertLessThanOrEqual(firstThread.anchor.quote.utf8.count, 64)
        XCTAssertEqual(firstThread.messageCount, 3)
        XCTAssertTrue(firstThread.messagesTruncated)
        XCTAssertEqual(firstThread.messages.count, 2)
        XCTAssertEqual(firstThread.messages[0].body, "First answer")
        XCTAssertEqual(firstThread.messages[1].body.utf8.count, 64)

        // Page 2 (offset 2).
        let page2 = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", includeResolved: true, limit: 2, offset: 2)
        )
        XCTAssertEqual(page2.totalCount, 3)
        XCTAssertFalse(page2.hasMore)
        XCTAssertFalse(page2.truncated)
        XCTAssertEqual(page2.threads.map(\.threadID), [t3.id])

        // Offset past end returns empty page with hasMore == false.
        let emptyPage = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", includeResolved: true, limit: 2, offset: 10)
        )
        XCTAssertEqual(emptyPage.totalCount, 3)
        XCTAssertTrue(emptyPage.threads.isEmpty)
        XCTAssertFalse(emptyPage.hasMore)
        XCTAssertFalse(emptyPage.truncated)

        // Filtering out resolved threads.
        let openOnly = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", includeResolved: false, limit: 5, offset: 0)
        )
        XCTAssertEqual(openOnly.totalCount, 2)
        XCTAssertEqual(openOnly.threads.map(\.threadID), [t1.id, t3.id])

        // Invalid pagination bounds rejected cleanly before store access.
        do {
            _ = try await service.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", limit: 0, offset: 0)
            )
            XCTFail("Expected invalidArguments for limit: 0")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .invalidArguments)
        }
        do {
            _ = try await service.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", limit: 1, offset: -1)
            )
            XCTFail("Expected invalidArguments for negative offset")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .invalidArguments)
        }
    }

    // MARK: - 4. Unauthorized, Read-Only, Revoked & Mid-Flight Revocation

    func testAuthorizationLevelsAndMidFlightRevocationAndDowngrade() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackAuth")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Work", isDirectory: true)
        let rev = try writeUTF8("# Proposal\n\nDetails.\n", to: "proposal.md", in: libRoot)

        let lib = makeLibrary(displayName: "Work", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "proposal.md")
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "proposal.md",
            anchoredRevision: rev
        )
        let initialPersistedBytes = try Data(contentsOf: commentStore.storageFileURL)

        let service = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)

        // 1. Unknown library UUID fails with accessDenied.
        do {
            _ = try await service.getComments(MCPGetCommentsRequest(libraryID: UUID(), path: "proposal.md"))
            XCTFail("Expected accessDenied for unknown library")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // 2. Registered but `.off` library fails with accessDenied on both read and reply.
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "proposal.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Should fail."
                )
            )
            XCTFail("Expected accessDenied for off library")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // 3. `.readOnly` allows get_comments but rejects reply_to_comment with writeAccessRequired.
        try accessStore.setAccessLevel(.readOnly, for: lib.id)
        let readResult = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "proposal.md")
        )
        XCTAssertEqual(readResult.threads.count, 1)

        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "proposal.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Attempt write on read-only grant."
                )
            )
            XCTFail("Expected writeAccessRequired on readOnly library")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .writeAccessRequired)
            XCTAssertEqual(error.code, .writeAccessRequired)
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), initialPersistedBytes)

        // 4. Mid-flight revocation during get_comments (before store read AND before return) leaks nothing.
        let revokeBeforeStoreReadService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeStoreRead: {
                try accessStore.revokeAccess(for: lib.id)
            })
        )
        do {
            _ = try await revokeBeforeStoreReadService.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "proposal.md")
            )
            XCTFail("Expected accessDenied after pre-store revocation")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        try accessStore.setAccessLevel(.readOnly, for: lib.id)
        let revokeBeforeReturnService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeReturnGetComments: {
                try accessStore.revokeAccess(for: lib.id)
            })
        )
        do {
            _ = try await revokeBeforeReturnService.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "proposal.md")
            )
            XCTFail("Expected accessDenied after mid-flight revocation")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // 5. Mid-flight downgrade (.readWrite -> .readOnly) inside write lock blocks mutation.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let downgradeBeforeCommitService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                try accessStore.setAccessLevel(.readOnly, for: lib.id)
            })
        )
        do {
            _ = try await downgradeBeforeCommitService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "proposal.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Must not commit after downgrade."
                )
            )
            XCTFail("Expected writeAccessRequired when downgraded before commit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .writeAccessRequired)
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), initialPersistedBytes)

        // 6. Mid-flight full revocation (.readWrite -> .off) inside write lock blocks mutation.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let revokeBeforeCommitService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                try accessStore.revokeAccess(for: lib.id)
            })
        )
        do {
            _ = try await revokeBeforeCommitService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "proposal.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Must not commit after revocation."
                )
            )
            XCTFail("Expected accessDenied when revoked before commit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), initialPersistedBytes)

        // 7. Authorized `.readWrite` reply succeeds as `.agent`, persists durably, and does NOT resolve thread.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let replyResponse = try await service.replyToComment(
            MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "proposal.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Added rollback verification checklist."
            )
        )
        XCTAssertEqual(replyResponse.libraryID, lib.id)
        XCTAssertEqual(replyResponse.path, "proposal.md")
        XCTAssertEqual(replyResponse.format, .markdown)
        XCTAssertEqual(replyResponse.revision, rev)
        XCTAssertFalse(replyResponse.thread.isResolved)
        XCTAssertEqual(replyResponse.reply.author, .agent)
        XCTAssertEqual(replyResponse.reply.body, "Added rollback verification checklist.")
        XCTAssertEqual(replyResponse.thread.messages.count, 2)
        XCTAssertEqual(replyResponse.thread.messages.last, replyResponse.reply)

        let reloaded = try await SharedCommentStore(stateURL: stateURL).thread(documentID: docID, threadID: thread.id)
        XCTAssertEqual(reloaded?.messages.count, 2)
        XCTAssertEqual(reloaded?.messages.last?.author, .agent)
        XCTAssertEqual(reloaded?.messages.last?.body, "Added rollback verification checklist.")
        XCTAssertEqual(reloaded?.isResolved, false)
    }

    // MARK: - 5. Mismatched Document/Thread & Stale Revision Checks

    func testMismatchedDocumentThreadAndStaleRevisionAndNonLeakyConflict() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackMismatch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libARoot = workspace.appendingPathComponent("LibA", isDirectory: true)
        let libBRoot = workspace.appendingPathComponent("LibB", isDirectory: true)

        let revA1 = try writeUTF8("# Doc A1\n", to: "alpha/notes.md", in: libARoot)
        let revA2 = try writeUTF8("# Doc A2\n", to: "beta/notes.md", in: libARoot)
        let revB = try writeUTF8("# Doc B\n", to: "alpha/notes.md", in: libBRoot)

        let libA = makeLibrary(displayName: "Lib A", root: libARoot)
        let libB = makeLibrary(displayName: "Lib B", root: libBRoot)
        try saveLibraries([libA, libB], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: libA.id)
        try accessStore.setAccessLevel(.readWrite, for: libB.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let threadA1 = try await seedThread(
            in: commentStore,
            libraryID: libA.id,
            relativePath: "alpha/notes.md",
            anchoredRevision: revA1
        )
        let threadA2 = try await seedThread(
            in: commentStore,
            libraryID: libA.id,
            relativePath: "beta/notes.md",
            anchoredRevision: revA2
        )
        let threadB = try await seedThread(
            in: commentStore,
            libraryID: libB.id,
            relativePath: "alpha/notes.md",
            anchoredRevision: revB
        )
        let initialPersistedBytes = try Data(contentsOf: commentStore.storageFileURL)

        let service = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)

        // 1. Thread from another folder with same filename (`beta/notes.md`) rejected on `alpha/notes.md`.
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: libA.id,
                    path: "alpha/notes.md",
                    expectedRevision: revA1,
                    threadID: threadA2.id,
                    body: "Cross-folder thread hijack attempt."
                )
            )
            XCTFail("Expected threadNotFound for thread belonging to beta/notes.md")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .threadNotFound(threadID: threadA2.id))
            XCTAssertEqual(error.code, .notFound)
            assertNoLeak(error, forbiddenSubstrings: ["beta/notes.md", libARoot.path])
        }

        // 2. Thread from another library with identical relative path rejected.
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: libA.id,
                    path: "alpha/notes.md",
                    expectedRevision: revA1,
                    threadID: threadB.id,
                    body: "Cross-library thread hijack attempt."
                )
            )
            XCTFail("Expected threadNotFound for thread belonging to libB")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .threadNotFound(threadID: threadB.id))
            XCTAssertEqual(error.code, .notFound)
            assertNoLeak(error, forbiddenSubstrings: [libB.displayName, libBRoot.path])
        }

        // 3. Stale expected_revision fails with conflict + current_revision and zero mutation.
        let staleRev = String(repeating: "0", count: 64)
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: libA.id,
                    path: "alpha/notes.md",
                    expectedRevision: staleRev,
                    threadID: threadA1.id,
                    body: "Reply against stale revision."
                )
            )
            XCTFail("Expected staleRevision conflict")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .staleRevision(expectedRevision: staleRev, currentRevision: revA1))
            XCTAssertEqual(error.code, .conflict)
            XCTAssertEqual(error.toolExecutionError.currentRevision, revA1)
        }

        // 4. File changes on disk right before commit -> caught by in-lock live revision check.
        let writeUpdatedDoc: @Sendable () throws -> Void = {
            let url = libARoot.appendingPathComponent("alpha/notes.md", isDirectory: false)
            try Data("# Doc A1 — human edited mid-flight\n".utf8).write(to: url, options: .atomic)
        }
        let expectedNewRev = DocumentRevisionHasher.sha256Hex(
            data: Data("# Doc A1 — human edited mid-flight\n".utf8)
        )
        let concurrentEditService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: writeUpdatedDoc)
        )
        do {
            _ = try await concurrentEditService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: libA.id,
                    path: "alpha/notes.md",
                    expectedRevision: revA1,
                    threadID: threadA1.id,
                    body: "Reply racing with human edit."
                )
            )
            XCTFail("Expected staleRevision when file changes before commit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .staleRevision(expectedRevision: revA1, currentRevision: expectedNewRev))
            XCTAssertEqual(error.toolExecutionError.currentRevision, expectedNewRev)
        }

        // 5. File changes AND access is revoked before commit -> accessDenied, NEVER leaks current_revision.
        let editAndRevokeService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                let url = libARoot.appendingPathComponent("alpha/notes.md", isDirectory: false)
                try Data("# Secret human edit after revoke\n".utf8).write(to: url, options: .atomic)
                try accessStore.revokeAccess(for: libA.id)
            })
        )
        do {
            _ = try await editAndRevokeService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: libA.id,
                    path: "alpha/notes.md",
                    expectedRevision: expectedNewRev,
                    threadID: threadA1.id,
                    body: "Must not leak new revision."
                )
            )
            XCTFail("Expected accessDenied when revoked alongside file edit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            XCTAssertNil(error.toolExecutionError.currentRevision)
        }

        // No failed attempt persisted any message to SharedCommentStore.
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), initialPersistedBytes)
    }

    // MARK: - 6. Path Guards, Exclusions, Symlinks, Root Swaps & Non-Leaky Store Errors

    func testExclusionsSymlinksTraversalRootSwapAndSanitizedErrors() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackGuards")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let outsideFile = workspace.appendingPathComponent("outside.md", isDirectory: false)
        try Data("# Outside Secret\n".utf8).write(to: outsideFile, options: .atomic)

        let normalRev = try writeUTF8("# Visible\n", to: "guide.md", in: libRoot)
        _ = try writeUTF8("# Excluded\n", to: "private/secret.md", in: libRoot)
        _ = try writeUTF8("# Hidden\n", to: ".hidden.md", in: libRoot)
        _ = try writeUTF8("# Package\n", to: "Archive.bundle/inside.md", in: libRoot)
        _ = try writeUTF8("plain text\n", to: "notes.txt", in: libRoot)

        let symlinkURL = libRoot.appendingPathComponent("escape.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        let lib = makeLibrary(
            displayName: "Docs",
            root: libRoot,
            exclusions: LibraryRecord.defaultExclusions + ["private"]
        )
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "guide.md")
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "guide.md",
            anchoredRevision: normalRev
        )

        let service = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)
        let forbidden = [workspace.path, libRoot.path, outsideFile.path]

        // Path traversal and invalid syntax.
        for badPath in ["", "../outside.md", "/etc/passwd", "~/guide.md", "a\\b.md", "a//b.md", "./guide.md", "guide.md/", "bad\0.md"] {
            do {
                _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: badPath))
                XCTFail("Expected invalidPath for '\(badPath)'")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error.code, .invalidPath)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
        }

        // Unsupported format.
        do {
            _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "notes.txt"))
            XCTFail("Expected unsupportedFormat")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .unsupportedFormat)
        }

        // Excluded, hidden, and macOS package paths.
        for excludedPath in ["private/secret.md", ".hidden.md", "Archive.bundle/inside.md"] {
            do {
                _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: excludedPath))
                XCTFail("Expected excludedPath for '\(excludedPath)'")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .excludedPath(path: excludedPath))
                XCTAssertEqual(error.code, .invalidPath)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
        }

        // Symlink escape rejected.
        do {
            _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "escape.md"))
            XCTFail("Expected symlinkNotAllowed")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .symlinkNotAllowed(path: "escape.md"))
            XCTAssertEqual(error.code, .invalidPath)
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }

        // Invalid expected_revision and empty/oversized reply body rejected before store mutation.
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: "NOT-A-SHA256",
                    threadID: thread.id,
                    body: "Hello"
                )
            )
            XCTFail("Expected invalidArguments for malformed expected_revision")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "   \n\t  "
                )
            )
            XCTFail("Expected invalidArguments for blank reply body")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "contains\0nul"
                )
            )
            XCTFail("Expected invalidArguments for NUL byte in reply body")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        let smallBodyService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: MCPFeedbackLimits(maxReplyBodyBytes: 8)
        )
        do {
            _ = try await smallBodyService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "0123456789"
                )
            )
            XCTFail("Expected payloadTooLarge for oversized reply body")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error.code, .payloadTooLarge)
        }

        // Pre-commit exclusion update inside write lock blocks reply without mutating store.
        let beforeExclusionBytes = try Data(contentsOf: commentStore.storageFileURL)
        let excludeBeforeCommitService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                let updatedLib = LibraryRecord(
                    id: lib.id,
                    displayName: lib.displayName,
                    rootPath: lib.rootPath,
                    exclusions: lib.exclusions + ["guide.md"]
                )
                try PersistenceStore(fileURL: stateURL).save(AppStateSnapshot(libraries: [updatedLib]))
            })
        )
        do {
            _ = try await excludeBeforeCommitService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "Must not commit after path excluded."
                )
            )
            XCTFail("Expected excludedPath when path is excluded right before commit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .excludedPath(path: "guide.md"))
            XCTAssertEqual(error.code, .invalidPath)
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeExclusionBytes)
        // Restore original exclusions.
        try saveLibraries([lib], to: stateURL)

        // Pre-commit symlink swap inside write lock blocks reply without mutating store.
        let guideURL = libRoot.appendingPathComponent("guide.md", isDirectory: false)
        let symlinkBeforeCommitService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                try FileManager.default.removeItem(at: guideURL)
                try FileManager.default.createSymbolicLink(at: guideURL, withDestinationURL: outsideFile)
            })
        )
        do {
            _ = try await symlinkBeforeCommitService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "Must not commit after symlink swap."
                )
            )
            XCTFail("Expected symlinkNotAllowed when file swapped to symlink before commit")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .symlinkNotAllowed(path: "guide.md"))
            XCTAssertEqual(error.code, .invalidPath)
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeExclusionBytes)
        // Restore regular guide.md.
        try FileManager.default.removeItem(at: guideURL)
        _ = try writeUTF8("# Visible\n", to: "guide.md", in: libRoot)

        // Deleted thread during reply is translated to non-leaky threadNotFound.
        let transientThread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "guide.md",
            anchoredRevision: normalRev
        )
        try await commentStore.deleteThread(documentID: docID, threadID: transientThread.id)
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: transientThread.id,
                    body: "Reply racing with delete."
                )
            )
            XCTFail("Expected threadNotFound after thread deletion")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .threadNotFound(threadID: transientThread.id))
            XCTAssertEqual(error.code, .notFound)
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }

        // Canonical on-disk path normalization on case-insensitive volumes.
        let volumeValues = try? libRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        if volumeValues?.volumeSupportsCaseSensitiveNames == false {
            let mixedCaseResp = try await service.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "GUIDE.MD")
            )
            XCTAssertEqual(mixedCaseResp.path, "guide.md")
            XCTAssertEqual(mixedCaseResp.threads.map(\.threadID), [thread.id])
        }

        // Corrupted SharedCommentStore storage is sanitized to storageUnavailable with zero path leaks.
        let savedValidStorage = try Data(contentsOf: commentStore.storageFileURL)
        try Data("{corrupted json".utf8).write(to: commentStore.storageFileURL, options: .atomic)
        do {
            _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "guide.md"))
            XCTFail("Expected storageUnavailable")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .storageUnavailable)
            XCTAssertEqual(error.code, .internalError)
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }
        try savedValidStorage.write(to: commentStore.storageFileURL, options: .atomic)

        // Lifetime invalidation propagates CancellationError without mutating store.
        let beforeCancelBytes = try Data(contentsOf: commentStore.storageFileURL)
        let cancelledService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            lifetimeCheck: { throw CancellationError() }
        )
        do {
            _ = try await cancelledService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "guide.md",
                    expectedRevision: normalRev,
                    threadID: thread.id,
                    body: "Should cancel."
                )
            )
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeCancelBytes)

        // Swapping library root directory (new inode) invalidates grant immediately.
        let movedAside = workspace.appendingPathComponent("DocsMoved", isDirectory: true)
        try FileManager.default.moveItem(at: libRoot, to: movedAside)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        _ = try writeUTF8("# Swapped Root\n", to: "guide.md", in: libRoot)

        do {
            _ = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "guide.md"))
            XCTFail("Expected accessDenied after root directory inode swap")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }
    }

    // MARK: - 7. Deterministic Real SharedCommentStore Integration & Lock-Wait Tests

    func testRealStoreInLockVerificationAndLiveSuccess() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackLiveSuccess")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("LiveShared", isDirectory: true)
        let rev = try writeUTF8("# Migration Plan\n\nRollout phase 2.\n", to: "plans/migration.md", in: libRoot)

        let lib = makeLibrary(displayName: "Live Shared", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let privateNoteStore = PrivateNoteStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "plans/migration.md")

        // Empty shared comments on a live document returns empty list + live revision.
        let publicService = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)
        let emptyResp = try await publicService.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plans/migration.md")
        )
        XCTAssertEqual(emptyResp.libraryID, lib.id)
        XCTAssertEqual(emptyResp.path, "plans/migration.md")
        XCTAssertEqual(emptyResp.format, .markdown)
        XCTAssertEqual(emptyResp.revision, rev)
        XCTAssertTrue(emptyResp.threads.isEmpty)
        XCTAssertEqual(emptyResp.totalCount, 0)
        XCTAssertFalse(emptyResp.hasMore)

        // Human creates one shared thread and one private note on the same document.
        let openThread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plans/migration.md",
            quote: "Rollout phase 2.",
            anchoredRevision: rev,
            initialBody: "How do we roll back if phase 2 fails?"
        )
        let resolvedThread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plans/migration.md",
            quote: "Migration Plan",
            anchoredRevision: rev,
            initialBody: "Title approved.",
            createdAt: Date(timeIntervalSince1970: 1_750_000_500),
            isResolved: true
        )
        _ = try await privateNoteStore.createNote(
            documentID: docID,
            anchor: makeAnchor(quote: "Rollout phase 2.", anchoredRevision: rev),
            body: "PRIVATE_DRAFT_THOUGHT_NEVER_FOR_AGENT"
        )

        // Probe inside `beforeCommitReauthorize` proves the pre-commit check runs while
        // `SharedCommentStore` holds its exclusive write lock (`O_EXLOCK`).
        let sawExclusiveLockHeld = OSAllocatedUnfairLock(initialState: false)
        let lockURL = commentStore.lockFileURL
        let probedService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeCommitReauthorize: {
                let held = Self.isExclusivelyLockedByAnotherDescriptor(lockURL)
                sawExclusiveLockHeld.withLock { $0 = held }
            })
        )

        // Reply to open thread succeeds as `.agent` without resolving the thread.
        let openReplyResp = try await probedService.replyToComment(
            MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plans/migration.md",
                expectedRevision: rev,
                threadID: openThread.id,
                body: "Added automated rollback steps to section 3."
            )
        )
        XCTAssertTrue(
            sawExclusiveLockHeld.withLock { $0 },
            "Pre-commit verification must run while holding SharedCommentStore's exclusive write lock"
        )
        XCTAssertEqual(openReplyResp.libraryID, lib.id)
        XCTAssertEqual(openReplyResp.path, "plans/migration.md")
        XCTAssertEqual(openReplyResp.format, .markdown)
        XCTAssertEqual(openReplyResp.revision, rev)
        XCTAssertFalse(openReplyResp.thread.isResolved)
        XCTAssertEqual(openReplyResp.reply.author, .agent)
        XCTAssertEqual(openReplyResp.reply.body, "Added automated rollback steps to section 3.")
        XCTAssertEqual(openReplyResp.thread.messages.count, 2)

        // Reply to an already-resolved thread preserves `isResolved == true` and `resolvedAt`.
        let resolvedReplyResp = try await publicService.replyToComment(
            MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plans/migration.md",
                expectedRevision: rev,
                threadID: resolvedThread.id,
                body: "Acknowledged, keeping title as approved."
            )
        )
        XCTAssertTrue(resolvedReplyResp.thread.isResolved)
        XCTAssertEqual(resolvedReplyResp.reply.author, .agent)

        // Fresh SharedCommentStore reload confirms durable persistence and preserved resolution metadata.
        let reloadedStore = SharedCommentStore(stateURL: stateURL)
        let persistedOpen = try await reloadedStore.thread(documentID: docID, threadID: openThread.id)
        XCTAssertEqual(persistedOpen?.messages.count, 2)
        XCTAssertEqual(persistedOpen?.messages.last?.author, .agent)
        XCTAssertEqual(persistedOpen?.isResolved, false)
        XCTAssertNil(persistedOpen?.resolvedAt)

        let persistedResolved = try await reloadedStore.thread(documentID: docID, threadID: resolvedThread.id)
        XCTAssertEqual(persistedResolved?.messages.count, 2)
        XCTAssertEqual(persistedResolved?.isResolved, true)
        XCTAssertEqual(persistedResolved?.resolvedAt, resolvedThread.resolvedAt)

        // Subsequent get_comments exposes both updated threads and still zero private notes or context.
        let afterReplyComments = try await publicService.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "plans/migration.md")
        )
        XCTAssertEqual(afterReplyComments.totalCount, 2)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let jsonString = String(decoding: try encoder.encode(afterReplyComments), as: UTF8.self)
        XCTAssertFalse(jsonString.contains("PRIVATE_DRAFT_THOUGHT_NEVER_FOR_AGENT"))
        XCTAssertFalse(jsonString.contains("PRIVATE_PREFIX_CONTEXT"))
        XCTAssertFalse(jsonString.contains("PRIVATE_SUFFIX_CONTEXT"))

        // User library folder stays completely clean (zero Neon Ink metadata or locks inside library root).
        let libraryContents = try FileManager.default.contentsOfDirectory(atPath: libRoot.path)
        XCTAssertEqual(libraryContents, ["plans"])
    }

    func testRealStoreRevocationDowngradeAndLifetimeEndWhileWaitingForWriteLock() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackLockWaitRevoke")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let rev = try writeUTF8("# Release Plan\n\nStep 1.\n", to: "plan.md", in: libRoot)

        let lib = makeLibrary(displayName: "Shared Project", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            anchoredRevision: rev
        )
        let baselineBytes = try Data(contentsOf: commentStore.storageFileURL)
        let forbidden = [workspace.path, libRoot.path, lib.displayName]
        let lockURL = commentStore.lockFileURL

        // 1. Full revocation while replyTask is waiting on SharedCommentStore's write lock.
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let sawLockHeldInRecheck = OSAllocatedUnfairLock(initialState: false)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        enteredWaitContinuation.yield(())
                        enteredWaitContinuation.finish()
                    },
                    beforeCommitReauthorize: {
                        let held = Self.isExclusivelyLockedByAnotherDescriptor(lockURL)
                        sawLockHeldInRecheck.withLock { $0 = held }
                    }
                )
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Must abort after revocation while waiting."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            // Revoke grant while replyTask is waiting for SharedCommentStore's write lock.
            try accessStore.revokeAccess(for: lib.id)

            // Release the write lock so replyTask enters SharedCommentStore.reply's lock body.
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected accessDenied after revocation while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                XCTAssertEqual(error.code, .accessDenied)
                XCTAssertNil(error.toolExecutionError.currentRevision)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertTrue(sawLockHeldInRecheck.withLock { $0 })
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 2. Downgrade (.readWrite -> .readOnly) while waiting on SharedCommentStore's write lock.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Must abort after downgrade while waiting."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            try accessStore.setAccessLevel(.readOnly, for: lib.id)
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected writeAccessRequired after downgrade while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .writeAccessRequired)
                XCTAssertEqual(error.code, .writeAccessRequired)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 3. Endpoint lifetime termination while waiting on SharedCommentStore's write lock.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let endpointActive = OSAllocatedUnfairLock(initialState: true)
            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                lifetimeCheck: {
                    guard endpointActive.withLock({ $0 }) else {
                        throw CancellationError()
                    }
                },
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Must abort after endpoint stops while waiting."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            endpointActive.withLock { $0 = false }
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected CancellationError after endpoint stop while waiting on write lock")
            } catch is CancellationError {
                // Expected.
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // Confirm fresh reload still shows only the single original human message.
        let reloadedThread = try await SharedCommentStore(stateURL: stateURL).thread(
            documentID: docID,
            threadID: thread.id
        )
        XCTAssertEqual(reloadedThread?.messages.count, 1)
    }

    func testRealStoreStaleRevisionExclusionRootSwapAndNoLeakageWhileWaitingForWriteLock() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackLockWaitStale")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let rev1 = try writeUTF8("# Migration\n\nVersion 1.\n", to: "plan.md", in: libRoot)

        let lib = makeLibrary(displayName: "Docs", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            anchoredRevision: rev1
        )
        let baselineBytes = try Data(contentsOf: commentStore.storageFileURL)
        let forbidden = [workspace.path, libRoot.path, lib.displayName]
        let lockURL = commentStore.lockFileURL

        // 1. Human edits file on disk while replyTask waits on SharedCommentStore's write lock -> staleRevision.
        let rev2: String
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev1,
                threadID: thread.id,
                body: "Reply against rev1 while human edits to rev2."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            rev2 = try writeUTF8("# Migration\n\nVersion 2 edited while waiting.\n", to: "plan.md", in: libRoot)
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected staleRevision after concurrent disk edit while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .staleRevision(expectedRevision: rev1, currentRevision: rev2))
                XCTAssertEqual(error.code, .conflict)
                XCTAssertEqual(error.toolExecutionError.currentRevision, rev2)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 2. File edited AND access revoked while waiting -> accessDenied, NEVER leaks rev3!
        let rev3: String
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev2,
                threadID: thread.id,
                body: "Must not leak rev3 after revoke."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            rev3 = try writeUTF8("# Migration\n\nSecret Version 3.\n", to: "plan.md", in: libRoot)
            try accessStore.revokeAccess(for: lib.id)
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected accessDenied when revoked alongside file edit while waiting")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                XCTAssertNil(error.toolExecutionError.currentRevision)
                assertNoLeak(error, forbiddenSubstrings: forbidden + [rev3])
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 3. Path added to library exclusions while waiting on write lock -> excludedPath, zero persistence.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must abort when excluded while waiting."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            let excludedLib = LibraryRecord(
                id: lib.id,
                displayName: lib.displayName,
                rootPath: lib.rootPath,
                exclusions: lib.exclusions + ["plan.md"]
            )
            try saveLibraries([excludedLib], to: stateURL)
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected excludedPath when path is excluded while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .excludedPath(path: "plan.md"))
                XCTAssertEqual(error.code, .invalidPath)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // Restore original exclusions.
        try saveLibraries([lib], to: stateURL)

        // 4. Thread deleted AND access revoked while waiting on write lock -> accessDenied (no threadNotFound leak).
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must fail closed as accessDenied even if thread disappeared."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            // Replace persisted threads with an empty valid file and revoke access before releasing lock.
            try Data("{\"schemaVersion\":1,\"threads\":[]}\n".utf8)
                .write(to: commentStore.storageFileURL, options: .atomic)
            try accessStore.revokeAccess(for: lib.id)
            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected accessDenied rather than leaking threadNotFound after revocation")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                XCTAssertEqual(error.code, .accessDenied)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
        }

        // Restore baseline thread and re-grant access for root swap test.
        try baselineBytes.write(to: commentStore.storageFileURL, options: .atomic)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        // 5. Library root directory swapped to a new inode with identical file bytes while waiting -> accessDenied.
        do {
            let lockFD = try acquireExclusiveLock(at: lockURL)
            var lockClosed = false
            defer {
                if !lockClosed {
                    _ = Darwin.close(lockFD)
                }
            }

            let (enteredWaitStream, enteredWaitContinuation) = AsyncStream.makeStream(of: Void.self)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    enteredWaitContinuation.yield(())
                    enteredWaitContinuation.finish()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must abort when root directory inode swaps while waiting."
            )
            let replyTask = Task {
                defer { enteredWaitContinuation.finish() }
                return try await service.replyToComment(request)
            }

            var reachedWriteWait = false
            for await _ in enteredWaitStream {
                reachedWriteWait = true
                break
            }
            XCTAssertTrue(reachedWriteWait)

            let movedAside = workspace.appendingPathComponent("DocsSwappedAside", isDirectory: true)
            try FileManager.default.moveItem(at: libRoot, to: movedAside)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            let swappedRev = try writeUTF8("# Migration\n\nSecret Version 3.\n", to: "plan.md", in: libRoot)
            XCTAssertEqual(swappedRev, rev3)

            _ = Darwin.close(lockFD)
            lockClosed = true

            do {
                _ = try await replyTask.value
                XCTFail("Expected accessDenied after library root inode swap while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                XCTAssertNil(error.toolExecutionError.currentRevision)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // Fresh reload confirms zero new messages were ever persisted across all aborted attempts.
        let persistedThread = try await SharedCommentStore(stateURL: stateURL).thread(
            documentID: docID,
            threadID: thread.id
        )
        XCTAssertEqual(persistedThread?.messages.count, 1)
    }

    func testRealStorePostCommitRevocationDoesNotLeakAndDirectBeforePersistAbort() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackPostCommitAndDirect")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Project", isDirectory: true)
        let rev = try writeUTF8("# Spec\n\nSection A.\n", to: "spec.md", in: libRoot)

        let lib = makeLibrary(displayName: "Project", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "spec.md")
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "spec.md",
            anchoredRevision: rev,
            initialBody: "Confidential reviewer feedback."
        )
        let beforeDirectAbortBytes = try Data(contentsOf: commentStore.storageFileURL)

        // 1. Direct SharedCommentStore.reply(..., beforePersist:) aborts inside write lock with zero disk write.
        let lockURL = commentStore.lockFileURL
        let lockWasHeldDuringBeforePersist = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await commentStore.reply(
                documentID: docID,
                threadID: thread.id,
                body: "Must not persist when beforePersist throws.",
                author: .agent,
                beforePersist: {
                    let held = Self.isExclusivelyLockedByAnotherDescriptor(lockURL)
                    lockWasHeldDuringBeforePersist.withLock { $0 = held }
                    throw AbortBeforePersistError()
                }
            )
            XCTFail("Expected AbortBeforePersistError")
        } catch let error as AbortBeforePersistError {
            XCTAssertEqual(error, AbortBeforePersistError())
        }
        XCTAssertTrue(lockWasHeldDuringBeforePersist.withLock { $0 })
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeDirectAbortBytes)

        // 2. Post-commit revocation before returning response fails closed without leaking prior messages.
        let postCommitRevokeService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(beforeReturnReply: {
                try accessStore.revokeAccess(for: lib.id)
            })
        )
        do {
            _ = try await postCommitRevokeService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "spec.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Authorized at commit time."
                )
            )
            XCTFail("Expected accessDenied when revoked before returning reply response")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            assertNoLeak(error, forbiddenSubstrings: ["Confidential reviewer feedback.", workspace.path, libRoot.path])
        }
    }
}
