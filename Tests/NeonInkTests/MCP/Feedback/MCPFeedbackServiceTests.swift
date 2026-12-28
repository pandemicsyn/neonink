import Darwin
import Foundation
@testable import NeonInkCore
@testable import NeonInkMCP
import os
import XCTest

final class MCPFeedbackServiceTests: XCTestCase {
    // MARK: - Test Harness & Helpers

    private struct AbortBeforePersistError: Error, Equatable, Sendable {}

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> String {
        let data = Data(text.utf8)
        try writeBytes(data, to: relativePath, in: root)
        return DocumentRevisionHasher.sha256Hex(data: data)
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
        var replyRespObj = try XCTUnwrap(JSONSerialization.jsonObject(with: replyRespData) as? [String: Any])
        XCTAssertEqual(
            Set(replyRespObj.keys),
            Set(["library_id", "path", "format", "revision", "thread", "reply", "truncated"])
        )
        XCTAssertEqual(replyRespObj.removeValue(forKey: "truncated") as? Bool, false)
        let legacy = try JSONSerialization.data(withJSONObject: replyRespObj)
        XCTAssertEqual(try decoder.decode(MCPReplyToCommentResponse.self, from: legacy), replyResp)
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
        // Escaped slashes would hide a leaked path from the checks below.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let respAJSON = String(decoding: try encoder.encode(respA), as: UTF8.self)
        XCTAssertFalse(respAJSON.contains(secretPrivateNoteBody))
        XCTAssertFalse(respAJSON.contains("PRIVATE_PREFIX_CONTEXT"))
        XCTAssertFalse(respAJSON.contains("PRIVATE_SUFFIX_CONTEXT"))
        XCTAssertFalse(respAJSON.contains(workspace.path))
        let leaked = String(decoding: try encoder.encode([workspace.path]), as: UTF8.self)
        XCTAssertTrue(leaked.contains(workspace.path), "The check must detect a leaked path.")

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
            maxQuoteBytes: 65, // odd, so a raw byte cut would split a two-byte "é"
            maxMessageBodyBytes: 64
        )
        let service = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: limits
        )

        let unlimited = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore,
                                           limits: .init(maxThreadsLimit: .max))
        let tail = try await unlimited.getComments(.init(libraryID: lib.id, path: "plan.md", includeResolved: true, limit: .max, offset: 1))
        XCTAssertEqual(tail.threads.map(\.threadID), [t2.id, t3.id])
        XCTAssertFalse(tail.hasMore)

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
        XCTAssertEqual(firstThread.anchor.quote, String(repeating: "é", count: 32))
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
        XCTAssertFalse(openOnly.hasMore)
        XCTAssertTrue(openOnly.truncated, "Clipped content must set the flag without another page.")

        // An accepted override replaces the default of two messages in either direction.
        for (requested, expected) in [(1, Array(t1.messages.suffix(1))), (3, t1.messages)] {
            let overridden = try await service.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md", limit: 1, maxMessagesPerThread: requested)
            )
            let thread = try XCTUnwrap(overridden.threads.first)
            XCTAssertEqual(thread.threadID, t1.id)
            XCTAssertEqual(thread.messages.map(\.messageID), expected.map(\.id))
            XCTAssertEqual(thread.messagesTruncated, requested == 1)
        }

        // A clipped quote, a clipped body and a shortened message list must each set the flag alone.
        let long = String(repeating: "x", count: 80)
        typealias Reply = (body: String, author: SharedCommentAuthor, createdAt: Date)
        let laterReplies: [Reply] = [
            ("Reply", .human, Date(timeIntervalSince1970: 201)),
            ("Reply", .human, Date(timeIntervalSince1970: 202))
        ]
        let cases: [(path: String, quote: String, body: String, replies: [Reply], truncated: Bool)] = [
            ("complete.md", "Quote", "Body", [], false),
            ("quote.md", long, "Body", [], true),
            ("body.md", "Quote", long, [], true),
            ("messages.md", "Quote", "Body", laterReplies, true)
        ]
        for (path, quote, body, replies, truncated) in cases {
            let revision = try writeUTF8("# Note\n", to: path, in: libRoot)
            try await seedThread(
                in: commentStore, libraryID: lib.id, relativePath: path, quote: quote, anchoredRevision: revision,
                initialBody: body, createdAt: Date(timeIntervalSince1970: 200), extraReplies: replies
            )
            let response = try await service.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: path, limit: limits.defaultThreadsLimit))
            XCTAssertEqual(response.totalCount, 1, path)
            XCTAssertFalse(response.hasMore, path)
            XCTAssertEqual(response.truncated, truncated, path)
        }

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
        XCTAssertFalse(replyResponse.truncated)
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

        let bounded = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore,
                                         limits: .init(maxMessageBodyBytes: 64))
        let longBody = String(repeating: "話", count: 32)
        let capped = try await bounded.replyToComment(.init(libraryID: lib.id, path: "proposal.md", expectedRevision: rev,
                                                            threadID: thread.id, body: longBody))
        XCTAssertFalse(capped.thread.messagesTruncated)
        XCTAssertLessThanOrEqual(capped.reply.body.utf8.count, 64)
        XCTAssertTrue(capped.truncated)
        let followUp = try await bounded.replyToComment(.init(libraryID: lib.id, path: "proposal.md", expectedRevision: rev,
                                                              threadID: thread.id, body: "Done"))
        XCTAssertTrue(followUp.truncated)
        XCTAssertFalse(followUp.thread.messagesTruncated)
        XCTAssertEqual(followUp.reply.body, "Done")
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

    func testRootSwappedAfterAuthorizationCannotRevealMissingFile() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let state = workspace.appendingPathComponent("state.json")
        let root = workspace.appendingPathComponent("Docs")
        let original = workspace.appendingPathComponent("Original")
        let revision = try writeUTF8("plan", to: "plan.md", in: root)
        let library = makeLibrary(displayName: "Docs", root: root)
        try saveLibraries([library], to: state)
        let access = MCPAccessStore(stateURL: state)
        try access.setAccessLevel(.readWrite, for: library.id)
        var hooks = MCPFeedbackHooks()
        hooks.beforeRootOpen = {
            try FileManager.default.moveItem(at: root, to: original)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        let service = MCPFeedbackService(accessStore: access, commentStore: SharedCommentStore(stateURL: state),
                                         lifetimeCheck: {
                                             // Restore the grant before the error path reauthorizes.
                                             if FileManager.default.fileExists(atPath: original.path) {
                                                 try FileManager.default.removeItem(at: root)
                                                 try FileManager.default.moveItem(at: original, to: root)
                                             }
                                         }, hooks: hooks)
        for write in [false, true] {
            do {
                if write {
                    _ = try await service.replyToComment(.init(libraryID: library.id, path: "plan.md",
                                                               expectedRevision: revision, threadID: UUID(), body: "Reply"))
                } else {
                    _ = try await service.getComments(.init(libraryID: library.id, path: "plan.md"))
                }
                XCTFail("Expected access denial")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        }
    }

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
        let beforeMalformedBytes = try Data(contentsOf: commentStore.storageFileURL)
        let malformedReplies = [
            ("malformed expected_revision", "NOT-A-SHA256", "Hello"),
            ("blank reply body", normalRev, "   \n\t  "),
            ("NUL byte in reply body", normalRev, "contains\0nul")
        ]
        for (label, revision, body) in malformedReplies {
            do {
                _ = try await service.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "guide.md",
                        expectedRevision: revision,
                        threadID: thread.id,
                        body: body
                    )
                )
                XCTFail("Expected invalidArguments for \(label)")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error.code, .invalidArguments, label)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeMalformedBytes, label)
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
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), beforeMalformedBytes)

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
        XCTAssertEqual(try allEntries(in: libRoot), ["plans", "plans/migration.md"])
        XCTAssertEqual(
            DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: libRoot.appendingPathComponent("plans/migration.md"))),
            rev
        )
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
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let sawLockHeldInRecheck = OSAllocatedUnfairLock(initialState: false)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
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
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            // Revoke grant while replyTask is waiting for SharedCommentStore's write lock.
            try accessStore.revokeAccess(for: lib.id)

            // Release the write lock so replyTask enters SharedCommentStore.reply's lock body.
            lock.release()

            do {
                _ = try await replyTask.value()
                XCTFail("Expected accessDenied after revocation while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                XCTAssertNil(error.toolExecutionError.currentRevision)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertTrue(sawLockHeldInRecheck.withLock { $0 })
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 2. Downgrade (.readWrite -> .readOnly) while waiting on SharedCommentStore's write lock.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Must abort after downgrade while waiting."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            try accessStore.setAccessLevel(.readOnly, for: lib.id)
            lock.release()

            do {
                _ = try await replyTask.value()
                XCTFail("Expected writeAccessRequired after downgrade while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .writeAccessRequired)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 3. Endpoint lifetime termination while waiting on SharedCommentStore's write lock.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let endpointActive = OSAllocatedUnfairLock(initialState: true)
            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                lifetimeCheck: {
                    guard endpointActive.withLock({ $0 }) else {
                        throw CancellationError()
                    }
                },
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev,
                threadID: thread.id,
                body: "Must abort after endpoint stops while waiting."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            endpointActive.withLock { $0 = false }
            lock.release()

            do {
                _ = try await replyTask.value()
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
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev1,
                threadID: thread.id,
                body: "Reply against rev1 while human edits to rev2."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            rev2 = try writeUTF8("# Migration\n\nVersion 2 edited while waiting.\n", to: "plan.md", in: libRoot)
            lock.release()

            do {
                _ = try await replyTask.value()
                XCTFail("Expected staleRevision after concurrent disk edit while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .staleRevision(expectedRevision: rev1, currentRevision: rev2))
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // 2. File edited AND access revoked while waiting -> accessDenied, NEVER leaks rev3!
        let rev3: String
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev2,
                threadID: thread.id,
                body: "Must not leak rev3 after revoke."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            rev3 = try writeUTF8("# Migration\n\nSecret Version 3.\n", to: "plan.md", in: libRoot)
            try accessStore.revokeAccess(for: lib.id)
            lock.release()

            do {
                _ = try await replyTask.value()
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
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must abort when excluded while waiting."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            let excludedLib = LibraryRecord(
                id: lib.id,
                displayName: lib.displayName,
                rootPath: lib.rootPath,
                exclusions: lib.exclusions + ["plan.md"]
            )
            try saveLibraries([excludedLib], to: stateURL)
            lock.release()

            do {
                _ = try await replyTask.value()
                XCTFail("Expected excludedPath when path is excluded while waiting on write lock")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .excludedPath(path: "plan.md"))
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
        }

        // Restore original exclusions.
        try saveLibraries([lib], to: stateURL)

        // 4. Thread deleted AND access revoked while waiting on write lock -> accessDenied (no threadNotFound leak).
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must fail closed as accessDenied even if thread disappeared."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            // Replace persisted threads with an empty valid file and revoke access before releasing lock.
            let emptiedBytes = Data("{\"schemaVersion\":1,\"threads\":[]}\n".utf8)
            try emptiedBytes.write(to: commentStore.storageFileURL, options: .atomic)
            try accessStore.revokeAccess(for: lib.id)
            lock.release()

            do {
                _ = try await replyTask.value()
                XCTFail("Expected accessDenied rather than leaking threadNotFound after revocation")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .accessDenied)
                assertNoLeak(error, forbiddenSubstrings: forbidden)
            }
            // Check before restoring the baseline, which would hide a write made ahead of the denial.
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), emptiedBytes)
        }

        // Restore baseline thread and re-grant access for root swap test.
        try baselineBytes.write(to: commentStore.storageFileURL, options: .atomic)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        // 5. Library root directory swapped to a new inode with identical file bytes while waiting -> accessDenied.
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(beforeStoreReply: {
                    reachedLock.fulfill()
                })
            )
            let request = MCPReplyToCommentRequest(
                libraryID: lib.id,
                path: "plan.md",
                expectedRevision: rev3,
                threadID: thread.id,
                body: "Must abort when root directory inode swaps while waiting."
            )
            let replyTask = PendingReply {
                try await service.replyToComment(request)
            }

            try await replyTask.wait(for: reachedLock, holding: lock)

            let movedAside = workspace.appendingPathComponent("DocsSwappedAside", isDirectory: true)
            try FileManager.default.moveItem(at: libRoot, to: movedAside)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            let swappedRev = try writeUTF8("# Migration\n\nSecret Version 3.\n", to: "plan.md", in: libRoot)
            XCTAssertEqual(swappedRev, rev3)

            lock.release()

            do {
                _ = try await replyTask.value()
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

    func testAccessRevokedDuringInLockRehashNeverDisclosesLiveRevision() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackRehashRevoke")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let docURL = libRoot.appendingPathComponent("plan.md", isDirectory: false)
        let rev1 = try writeUTF8("# Plan\n\nVersion 1.\n", to: "plan.md", in: libRoot)
        let edited = Data("# Plan\n\nSecret version 2.\n".utf8)
        let rev2 = DocumentRevisionHasher.sha256Hex(data: edited)

        let lib = makeLibrary(displayName: "Docs", root: libRoot)
        try saveLibraries([lib], to: stateURL)
        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let commentStore = SharedCommentStore(stateURL: stateURL)
        let thread = try await seedThread(
            in: commentStore, libraryID: lib.id, relativePath: "plan.md", anchoredRevision: rev1
        )
        let baselineBytes = try Data(contentsOf: commentStore.storageFileURL)

        // The in-lock grant check has already passed when the rehash starts, so only the check
        // made just before reporting the conflict can keep the new revision private.
        let rehashCount = OSAllocatedUnfairLock(initialState: 0)
        let service = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            hooks: MCPFeedbackHooks(
                beforeStoreReply: { try edited.write(to: docURL, options: .atomic) },
                onInLockFullRehash: {
                    rehashCount.withLock { $0 += 1 }
                    do {
                        try accessStore.revokeAccess(for: lib.id)
                    } catch {
                        XCTFail("Could not revoke access during the rehash: \(error)")
                    }
                }
            )
        )
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "plan.md",
                    expectedRevision: rev1,
                    threadID: thread.id,
                    body: "Must not learn the new revision."
                )
            )
            XCTFail("Expected accessDenied when access is revoked during the rehash")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            XCTAssertNil(error.toolExecutionError.currentRevision)
            assertNoLeak(error, forbiddenSubstrings: [workspace.path, lib.displayName, rev2])
        }
        XCTAssertEqual(rehashCount.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), baselineBytes)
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
        let committedDocs = OSAllocatedUnfairLock(initialState: [DocumentID]())
        let postCommitRevokeService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            onReplyCommitted: { doc in
                committedDocs.withLock { $0.append(doc) }
            },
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
        XCTAssertEqual(committedDocs.withLock { $0 }, [docID])
    }

    // MARK: - 8. Full-Thread Capacity Error & Revocation Privacy (F28)

    func testFullThreadCapacityReturnsRecoverablePayloadTooLargeAndPreservesRevocationPrivacy() async throws {
        // Verify canonical 200-message wire mapping.
        let canonicalCapError = MCPFeedbackError.threadCapacityExceeded(limit: AnnotationLimits.maxMessagesPerThread)
        XCTAssertEqual(canonicalCapError.code, .payloadTooLarge)
        XCTAssertEqual(canonicalCapError.toolExecutionError.code, .payloadTooLarge)
        XCTAssertTrue(
            canonicalCapError.toolExecutionError.message.contains("\(AnnotationLimits.maxMessagesPerThread)")
        )

        let workspace = try makeTempDirectory(prefix: "MCPFeedbackFullThread")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Project", isDirectory: true)
        let rev = try writeUTF8("# Rollout\n\nPhase 1.\n", to: "rollout.md", in: libRoot)

        let lib = makeLibrary(displayName: "Project", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(
            stateURL: stateURL,
            maxThreadsPerDocument: 10,
            maxMessagesPerThread: 3,
            maxTotalThreads: 50
        )
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "rollout.md",
            anchoredRevision: rev,
            initialBody: "Message 1",
            extraReplies: [
                (body: "Message 2", author: .agent, createdAt: Date(timeIntervalSince1970: 1_750_000_001)),
                (body: "Message 3", author: .human, createdAt: Date(timeIntervalSince1970: 1_750_000_002))
            ]
        )
        let fullStoreBytes = try Data(contentsOf: commentStore.storageFileURL)
        let forbidden = [workspace.path, libRoot.path, lib.displayName]

        // 1. Direct service call returns deterministic `.threadCapacityExceeded(limit: 3)` -> `payload_too_large`.
        let serviceNotifications = OSAllocatedUnfairLock(initialState: [DocumentID]())
        let service = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            onReplyCommitted: { doc in serviceNotifications.withLock { $0.append(doc) } }
        )
        do {
            _ = try await service.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "rollout.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Message 4 over limit"
                )
            )
            XCTFail("Expected threadCapacityExceeded on full thread")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .threadCapacityExceeded(limit: 3))
            XCTAssertTrue(error.toolExecutionError.message.contains("3"))
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }
        XCTAssertTrue(serviceNotifications.withLock { $0 }.isEmpty)
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), fullStoreBytes)

        // 2. Through MCPLiveToolHandler, full thread surfaces as recoverable `payload_too_large`, NOT `internal_error`.
        let handlerNotifications = OSAllocatedUnfairLock(initialState: [DocumentID]())
        let handler = MCPLiveToolHandler(
            accessStore: accessStore,
            reviewQueue: MCPReviewQueue(stateURL: stateURL),
            commentStore: commentStore,
            onFeedbackChange: { doc in handlerNotifications.withLock { $0.append(doc) } }
        )
        do {
            _ = try await handler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "rollout.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Message 4 via live handler"
                )
            )
            XCTFail("Expected MCPToolExecutionError(.payloadTooLarge) via MCPLiveToolHandler")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .payloadTooLarge)
            XCTAssertTrue(error.message.contains("3"))
            XCTAssertFalse(error.message.contains(workspace.path))
            XCTAssertFalse(error.message.contains(libRoot.path))
        }
        XCTAssertTrue(handlerNotifications.withLock { $0 }.isEmpty)
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), fullStoreBytes)

        // 3. Privacy + concurrency: revocation while waiting on write lock for a FULL thread
        //    returns `.accessDenied` without disclosing thread existence or fullness.
        let lock = try HeldWriteLock(at: commentStore.lockFileURL)
        defer { lock.release() }

        let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
        let lockWaitService = MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            onReplyCommitted: { doc in serviceNotifications.withLock { $0.append(doc) } },
            hooks: MCPFeedbackHooks(beforeStoreReply: {
                reachedLock.fulfill()
            })
        )
        let replyTask = PendingReply {
            try await lockWaitService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "rollout.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Must not disclose fullness after revoke"
                )
            )
        }

        try await replyTask.wait(for: reachedLock, holding: lock)

        try accessStore.revokeAccess(for: lib.id)
        lock.release()

        do {
            _ = try await replyTask.value()
            XCTFail("Expected accessDenied when revoked while waiting for full thread")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
            assertNoLeak(error, forbiddenSubstrings: forbidden)
        }
        XCTAssertTrue(serviceNotifications.withLock { $0 }.isEmpty)
        XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), fullStoreBytes)
    }

    // MARK: - 9. Post-Commit Refresh & No False Errors on Downgrade (F29)

    func testPostCommitRefreshOnRevocationExclusionStopAndNoFalseErrorOnDowngrade() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackPostCommitRefresh")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Workspace", isDirectory: true)
        let rev = try writeUTF8("# Spec\n\nRollback details.\n", to: "spec.md", in: libRoot)

        let lib = makeLibrary(displayName: "Workspace", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let docID = DocumentID(libraryID: lib.id, relativePath: "spec.md")
        let secretHumanComment = "CONFIDENTIAL_HUMAN_FEEDBACK_NEVER_DISCLOSE_AFTER_REVOKE"
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "spec.md",
            anchoredRevision: rev,
            initialBody: secretHumanComment
        )

        // Each case needs its own handler and notification log.
        func makeHandler() -> (MCPLiveToolHandler, OSAllocatedUnfairLock<[DocumentID]>) {
            let notified = OSAllocatedUnfairLock(initialState: [DocumentID]())
            let handler = MCPLiveToolHandler(
                accessStore: accessStore,
                reviewQueue: MCPReviewQueue(stateURL: stateURL),
                commentStore: commentStore,
                onFeedbackChange: { id in notified.withLock { $0.append(id) } }
            )
            return (handler, notified)
        }

        // 1. Post-commit revocation via MCPLiveToolHandler:
        //    - Reply commits durably
        //    - `onFeedbackChange` STILL fires once for the canonical DocumentID
        //    - Caller gets `access_denied` with ZERO disclosure of prior reviewer feedback.
        do {
            let (liveHandler, notified) = makeHandler()
            var handler = liveHandler
            handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeReturnReply: {
                try accessStore.revokeAccess(for: lib.id)
            })

            do {
                _ = try await handler.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "spec.md",
                        expectedRevision: rev,
                        threadID: thread.id,
                        body: "Committed before post-commit revoke."
                    )
                )
                XCTFail("Expected access_denied after post-commit revocation")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .accessDenied)
                XCTAssertFalse(error.message.contains(secretHumanComment))
                XCTAssertFalse(error.message.contains(workspace.path))
            }

            XCTAssertEqual(notified.withLock { $0 }, [docID])
            let reloaded = try await SharedCommentStore(stateURL: stateURL).thread(documentID: docID, threadID: thread.id)
            XCTAssertEqual(reloaded?.messages.count, 2)
            XCTAssertEqual(reloaded?.messages.last?.body, "Committed before post-commit revoke.")
        }

        // 2. Post-commit path exclusion via MCPLiveToolHandler:
        //    - Reply commits durably and fires `onFeedbackChange` once
        //    - Caller gets `invalid_path` with zero disclosure of prior feedback.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let (liveHandler, notified) = makeHandler()
            var handler = liveHandler
            handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeReturnReply: {
                let excludedLib = LibraryRecord(
                    id: lib.id,
                    displayName: lib.displayName,
                    rootPath: lib.rootPath,
                    exclusions: lib.exclusions + ["spec.md"]
                )
                try PersistenceStore(fileURL: stateURL).save(AppStateSnapshot(libraries: [excludedLib]))
            })

            do {
                _ = try await handler.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "spec.md",
                        expectedRevision: rev,
                        threadID: thread.id,
                        body: "Committed before post-commit exclusion."
                    )
                )
                XCTFail("Expected invalid_path after post-commit exclusion")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .invalidPath)
                XCTAssertFalse(error.message.contains(secretHumanComment))
            }

            XCTAssertEqual(notified.withLock { $0 }, [docID])
            let reloaded = try await SharedCommentStore(stateURL: stateURL).thread(documentID: docID, threadID: thread.id)
            XCTAssertEqual(reloaded?.messages.count, 3)
            XCTAssertEqual(reloaded?.messages.last?.body, "Committed before post-commit exclusion.")
        }

        // Restore exclusions.
        try saveLibraries([lib], to: stateURL)

        // 3. Post-commit server stop (`lifetime.invalidate()`) via MCPLiveToolHandler:
        //    - Reply commits durably and fires `onFeedbackChange` once
        //    - Caller receives `CancellationError`.
        do {
            let (liveHandler, notified) = makeHandler()
            var handler = liveHandler
            let lifetime = MCPServiceLifetime()
            handler.lifetime = lifetime
            handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeReturnReply: {
                lifetime.invalidate()
            })

            do {
                _ = try await handler.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "spec.md",
                        expectedRevision: rev,
                        threadID: thread.id,
                        body: "Committed before server stop."
                    )
                )
                XCTFail("Expected CancellationError after post-commit server stop")
            } catch is CancellationError {
                // Expected.
            }

            XCTAssertEqual(notified.withLock { $0 }, [docID])
            let reloaded = try await SharedCommentStore(stateURL: stateURL).thread(documentID: docID, threadID: thread.id)
            XCTAssertEqual(reloaded?.messages.count, 4)
            XCTAssertEqual(reloaded?.messages.last?.body, "Committed before server stop.")
        }

        // 4. Post-commit downgrade (`.readWrite` -> `.readOnly`) via MCPLiveToolHandler:
        //    - Reply already committed under strictly verified `.readWrite` inside lock
        //    - Caller still holds read scope, so response succeeds with ZERO duplicate-inducing
        //      false `write_access_required` error, and `onFeedbackChange` fires once!
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        do {
            let (liveHandler, notified) = makeHandler()
            var handler = liveHandler
            handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeReturnReply: {
                try accessStore.setAccessLevel(.readOnly, for: lib.id)
            })

            let response = try await handler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "spec.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: "Committed before read-only downgrade."
                )
            )
            XCTAssertEqual(response.reply.author, .agent)
            XCTAssertEqual(response.reply.body, "Committed before read-only downgrade.")
            XCTAssertEqual(response.thread.messageCount, 5)
            XCTAssertEqual(notified.withLock { $0 }, [docID])
        }

        // 5. In-lock pre-commit downgrade (`.readWrite` -> `.readOnly`) MUST abort without persisting
        //    and MUST NOT fire `onFeedbackChange`.
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let bytesBeforeInLockDowngrade = try Data(contentsOf: commentStore.storageFileURL)
        do {
            let (liveHandler, notified) = makeHandler()
            var handler = liveHandler
            handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeCommitReauthorize: {
                try accessStore.setAccessLevel(.readOnly, for: lib.id)
            })

            do {
                _ = try await handler.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "spec.md",
                        expectedRevision: rev,
                        threadID: thread.id,
                        body: "Must abort in-lock on downgrade."
                    )
                )
                XCTFail("Expected write_access_required on in-lock downgrade")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .writeAccessRequired)
            }

            XCTAssertTrue(notified.withLock { $0 }.isEmpty)
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), bytesBeforeInLockDowngrade)
        }
    }

    // MARK: - 10. In-Lock Fast Fingerprint & Fallback Re-Hash Determinism (F56)

    private func overwriteInPlaceSameInode(_ text: String, at url: URL) throws -> String {
        let data = Data(text.utf8)
        let fd = Darwin.open(url.path, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else {
            XCTFail("Failed to open \(url.path) for in-place write: errno=\(errno)")
            throw POSIXError(.EIO)
        }
        defer { _ = Darwin.close(fd) }

        let written = data.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return 0 }
            return Darwin.pwrite(fd, base, rawBuffer.count, 0)
        }
        XCTAssertEqual(written, data.count)
        XCTAssertEqual(Darwin.ftruncate(fd, off_t(data.count)), 0)
        return DocumentRevisionHasher.sha256Hex(data: data)
    }

    /// Reads the volume's write generation count without the production reader, so a broken reader
    /// cannot make the fast-path checks below skip themselves.
    private func independentWriteGenerationCount(atPath path: String) -> UInt32? {
        struct Reply {
            var length: UInt32 = 0
            var returned = attribute_set_t()
            var generation: UInt32 = 0
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_GEN_COUNT)
        var reply = Reply()
        let status = Darwin.getattrlist(path, &request, &reply, MemoryLayout<Reply>.size, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        guard status == 0,
              reply.returned.commonattr & attrgroup_t(ATTR_CMN_GEN_COUNT) != 0,
              reply.generation != 0 else { return nil }
        return reply.generation
    }

    func testInLockFastFingerprintSkipsRehashWhenUnchangedAndFallsBackSafely() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackFastFingerprint")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let originalText = "# Plan\n\nStep AAAA.\n"
        let docURL = libRoot.appendingPathComponent("plan.md", isDirectory: false)
        let rev1 = try writeUTF8(originalText, to: "plan.md", in: libRoot)

        let lib = makeLibrary(displayName: "Docs", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)

        let commentStore = SharedCommentStore(stateURL: stateURL)
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "plan.md",
            anchoredRevision: rev1
        )
        let lockURL = commentStore.lockFileURL

        // Detect whether this test volume supports kernel ATTR_CMN_GEN_COUNT (APFS/HFS+ on macOS does).
        let volumeGeneration = independentWriteGenerationCount(atPath: docURL.path)
        let supportsWriteGenCount = volumeGeneration != nil
        do {
            let fd = Darwin.open(docURL.path, O_RDONLY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { _ = Darwin.close(fd) }
            XCTAssertEqual(PinnedFileAccess.dataWriteGenerationCount(forFD: fd), volumeGeneration)
        }

        // 1. Unchanged file while waiting on write lock skips full SHA-256 re-hash inside lock.
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let sawLockHeld = OSAllocatedUnfairLock(initialState: false)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
                    },
                    beforeCommitReauthorize: {
                        let held = Self.isExclusivelyLockedByAnotherDescriptor(lockURL)
                        sawLockHeld.withLock { $0 = held }
                    },
                    onInLockFullRehash: {
                        rehashCount.withLock { $0 += 1 }
                    }
                )
            )

            let task = PendingReply {
                try await service.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "plan.md",
                        expectedRevision: rev1,
                        threadID: thread.id,
                        body: "Fast path unchanged reply."
                    )
                )
            }
            try await task.wait(for: reachedLock, holding: lock)
            lock.release()

            let response = try await task.value()
            XCTAssertEqual(response.reply.body, "Fast path unchanged reply.")
            XCTAssertTrue(sawLockHeld.withLock { $0 })
            if supportsWriteGenCount {
                XCTAssertEqual(rehashCount.withLock { $0 }, 0)
            }
        }

        // 2. Metadata-only mtime touch while waiting on lock still hits data-only fast path.
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
                    },
                    onInLockFullRehash: {
                        rehashCount.withLock { $0 += 1 }
                    }
                )
            )

            let task = PendingReply {
                try await service.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "plan.md",
                        expectedRevision: rev1,
                        threadID: thread.id,
                        body: "Fast path after metadata touch."
                    )
                )
            }
            try await task.wait(for: reachedLock, holding: lock)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_750_009_999)],
                ofItemAtPath: docURL.path
            )
            lock.release()

            let response = try await task.value()
            XCTAssertEqual(response.reply.body, "Fast path after metadata touch.")
            if supportsWriteGenCount {
                XCTAssertEqual(rehashCount.withLock { $0 }, 0)
            }
        }

        // 3. Atomic rewrite with IDENTICAL bytes (new inode) triggers fallback re-hash and succeeds.
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
                    },
                    onInLockFullRehash: {
                        rehashCount.withLock { $0 += 1 }
                    }
                )
            )

            let task = PendingReply {
                try await service.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "plan.md",
                        expectedRevision: rev1,
                        threadID: thread.id,
                        body: "Atomic rewrite with identical bytes."
                    )
                )
            }
            try await task.wait(for: reachedLock, holding: lock)
            let rewrittenRev = try writeUTF8(originalText, to: "plan.md", in: libRoot)
            XCTAssertEqual(rewrittenRev, rev1)
            lock.release()

            let response = try await task.value()
            XCTAssertEqual(response.reply.body, "Atomic rewrite with identical bytes.")
            XCTAssertEqual(rehashCount.withLock { $0 }, 1)
        }

        // 4. Same-inode, same-byte-length in-place overwrite while waiting on lock MUST trigger
        //    re-hash and reject with `.staleRevision` and zero persistence.
        let bytesBeforeInPlace = try Data(contentsOf: commentStore.storageFileURL)
        let editedSameLengthText = "# Plan\n\nStep BBBB.\n"
        XCTAssertEqual(editedSameLengthText.utf8.count, originalText.utf8.count)
        let rev2: String
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let service = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
                    },
                    onInLockFullRehash: {
                        rehashCount.withLock { $0 += 1 }
                    }
                )
            )

            let task = PendingReply {
                try await service.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "plan.md",
                        expectedRevision: rev1,
                        threadID: thread.id,
                        body: "Must reject same-inode same-size edit."
                    )
                )
            }
            try await task.wait(for: reachedLock, holding: lock)
            rev2 = try overwriteInPlaceSameInode(editedSameLengthText, at: docURL)
            XCTAssertNotEqual(rev2, rev1)
            lock.release()

            do {
                _ = try await task.value()
                XCTFail("Expected staleRevision after same-inode same-size in-place edit")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .staleRevision(expectedRevision: rev1, currentRevision: rev2))
            }
            XCTAssertEqual(rehashCount.withLock { $0 }, 1)
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), bytesBeforeInPlace)
        }

        // 5. When kernel write generation count is unavailable (`mmap`'d file or unsupported volume),
        //    in-lock check fails closed to full SHA-256 re-hash for both unchanged and edited files.
        do {
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let fallbackService = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    onInLockFullRehash: { rehashCount.withLock { $0 += 1 } },
                    forceUnavailableWriteGenerationCount: true
                )
            )

            let okResp = try await fallbackService.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "plan.md",
                    expectedRevision: rev2,
                    threadID: thread.id,
                    body: "Fallback rehash on unchanged doc."
                )
            )
            XCTAssertEqual(okResp.reply.body, "Fallback rehash on unchanged doc.")
            XCTAssertEqual(rehashCount.withLock { $0 }, 1)
        }

        let bytesBeforeFallbackEdit = try Data(contentsOf: commentStore.storageFileURL)
        do {
            let lock = try HeldWriteLock(at: lockURL)
            defer { lock.release() }

            let reachedLock = XCTestExpectation(description: "Reply reached the write lock")
            let rehashCount = OSAllocatedUnfairLock(initialState: 0)
            let fallbackService = MCPFeedbackService(
                accessStore: accessStore,
                commentStore: commentStore,
                hooks: MCPFeedbackHooks(
                    beforeStoreReply: {
                        reachedLock.fulfill()
                    },
                    onInLockFullRehash: { rehashCount.withLock { $0 += 1 } },
                    forceUnavailableWriteGenerationCount: true
                )
            )

            let task = PendingReply {
                try await fallbackService.replyToComment(
                    MCPReplyToCommentRequest(
                        libraryID: lib.id,
                        path: "plan.md",
                        expectedRevision: rev2,
                        threadID: thread.id,
                        body: "Fallback must catch same-size in-place edit."
                    )
                )
            }
            try await task.wait(for: reachedLock, holding: lock)
            let rev3 = try overwriteInPlaceSameInode("# Plan\n\nStep CCCC.\n", at: docURL)
            lock.release()

            do {
                _ = try await task.value()
                XCTFail("Expected staleRevision in unavailable-gen-count fallback")
            } catch let error as MCPFeedbackError {
                XCTAssertEqual(error, .staleRevision(expectedRevision: rev2, currentRevision: rev3))
            }
            XCTAssertEqual(rehashCount.withLock { $0 }, 1)
            XCTAssertEqual(try Data(contentsOf: commentStore.storageFileURL), bytesBeforeFallbackEdit)
        }
    }

    // MARK: - 11. Limit Alignment, Canonical UUID Helpers & Precomputed Sorting (F90, F115, F116)

    func testFeedbackLimitsCanonicalAlignmentAndCanonicalUUIDHelpers() async throws {
        // 1. Default feedback limits match canonical MCPInputLimits defaults with zero drift.
        let defaultInput = MCPInputLimits.default
        let defaultFeedback = MCPFeedbackLimits.default
        XCTAssertEqual(defaultFeedback.maxPathBytes, defaultInput.maxPathBytes)
        XCTAssertEqual(defaultFeedback.maxReplyBodyBytes, MCPInputLimits.defaultMaxReplyBodyBytes)
        XCTAssertEqual(defaultFeedback.defaultThreadsLimit, MCPInputLimits.defaultCommentsLimit)
        XCTAssertEqual(defaultFeedback.maxThreadsLimit, MCPInputLimits.defaultMaxCommentsLimit)
        XCTAssertEqual(defaultFeedback.maxOffset, defaultInput.maxListOffset)
        XCTAssertEqual(defaultFeedback.defaultMessagesPerThread, MCPInputLimits.defaultMessagesPerThread)
        XCTAssertEqual(defaultFeedback.maxMessagesPerThread, MCPInputLimits.defaultMaxMessagesPerThread)
        XCTAssertEqual(MCPFeedbackLimits(inputLimits: defaultInput), defaultFeedback)

        // 2. Custom smaller MCPInputLimits clamps default page and per-thread message limits.
        let customInput = MCPInputLimits(
            maxPathBytes: 128,
            maxListOffset: 12,
            maxCommentsLimit: 7,
            maxMessagesPerThread: 4,
            maxReplyBodyBytes: 32
        )
        XCTAssertEqual(customInput.defaultCommentsPageLimit, 7)
        XCTAssertEqual(customInput.defaultMessagesPerThreadLimit, 4)

        let derived = MCPFeedbackLimits(inputLimits: customInput)
        XCTAssertEqual(derived.maxPathBytes, 128)
        XCTAssertEqual(derived.maxReplyBodyBytes, 32)
        XCTAssertEqual(derived.defaultThreadsLimit, 7)
        XCTAssertEqual(derived.maxThreadsLimit, 7)
        XCTAssertEqual(derived.maxOffset, 12)
        XCTAssertEqual(derived.defaultMessagesPerThread, 4)
        XCTAssertEqual(derived.maxMessagesPerThread, 4)

        // 3. MCPLiveToolHandler enforces custom MCPInputLimits end-to-end on feedback tools.
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackCustomLimits")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Shared", isDirectory: true)
        let rev = try writeUTF8("# Doc\n", to: "doc.md", in: libRoot)
        let lib = makeLibrary(displayName: "Shared", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: lib.id)
        let commentStore = SharedCommentStore(stateURL: stateURL)
        let thread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "doc.md",
            anchoredRevision: rev
        )

        let handler = MCPLiveToolHandler(
            accessStore: accessStore,
            reviewQueue: MCPReviewQueue(stateURL: stateURL),
            commentStore: commentStore,
            limits: customInput
        )

        do {
            _ = try await handler.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "doc.md", limit: 8, offset: 0)
            )
            XCTFail("Expected invalid_arguments when limit exceeds custom maxCommentsLimit")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        do {
            _ = try await handler.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "doc.md", limit: 5, offset: 13)
            )
            XCTFail("Expected invalid_arguments when offset exceeds custom maxListOffset")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        do {
            _ = try await handler.getComments(
                MCPGetCommentsRequest(libraryID: lib.id, path: "doc.md", limit: 5, offset: 0, maxMessagesPerThread: 5)
            )
            XCTFail("Expected invalid_arguments when maxMessagesPerThread exceeds custom limit")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .invalidArguments)
        }

        do {
            _ = try await handler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: lib.id,
                    path: "doc.md",
                    expectedRevision: rev,
                    threadID: thread.id,
                    body: String(repeating: "a", count: 33)
                )
            )
            XCTFail("Expected payload_too_large when reply body exceeds custom maxReplyBodyBytes")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .payloadTooLarge)
        }

        // 4. Shared canonical UUID helpers encode lowercase and reject malformed UUIDs in both wire & feedback DTOs.
        let uuid = UUID()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let summary = MCPSharedLibrarySummary(libraryID: uuid, displayName: "Shared", accessLevel: .readOnly)
        let summaryData = try encoder.encode(summary)
        let summaryObj = try XCTUnwrap(JSONSerialization.jsonObject(with: summaryData) as? [String: Any])
        XCTAssertEqual(summaryObj["library_id"] as? String, uuid.uuidString.lowercased())

        let upperSummaryJSON = Data("""
        {"library_id":"\(uuid.uuidString.uppercased())","display_name":"Shared","access_level":"read_only"}
        """.utf8)
        XCTAssertEqual(try decoder.decode(MCPSharedLibrarySummary.self, from: upperSummaryJSON), summary)

        let badSummaryJSON = Data("""
        {"library_id":"not-a-uuid","display_name":"Shared","access_level":"read_only"}
        """.utf8)
        XCTAssertThrowsError(try decoder.decode(MCPSharedLibrarySummary.self, from: badSummaryJSON))

        let badGetCommentsJSON = Data("""
        {"library_id":"not-a-uuid","path":"doc.md"}
        """.utf8)
        XCTAssertThrowsError(try decoder.decode(MCPGetCommentsRequest.self, from: badGetCommentsJSON))
    }

    func testGetCommentsDeterministicSortingWithOutOfOrderMessagesAndTieBreaking() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPFeedbackSorting")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libRoot = workspace.appendingPathComponent("Shared", isDirectory: true)
        let rev = try writeUTF8("# Sorting\n\nBody.\n", to: "sort.md", in: libRoot)
        let lib = makeLibrary(displayName: "Shared", root: libRoot)
        try saveLibraries([lib], to: stateURL)

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readOnly, for: lib.id)
        let commentStore = SharedCommentStore(stateURL: stateURL)

        // Thread A starts at t=500, but has an earlier reply at t=100 -> earliest message date is 100.
        let threadWithEarlierReply = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "sort.md",
            quote: "Early reply",
            anchoredRevision: rev,
            initialBody: "Started at 500",
            createdAt: Date(timeIntervalSince1970: 500),
            extraReplies: [
                (body: "Clock-skewed reply at 100", author: .agent, createdAt: Date(timeIntervalSince1970: 100))
            ]
        )

        // Two threads sharing identical earliest timestamp t=300 -> must tie-break by lowercase UUID ascending.
        let tie1 = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "sort.md",
            quote: "Tie 1",
            anchoredRevision: rev,
            initialBody: "At 300 A",
            createdAt: Date(timeIntervalSince1970: 300)
        )
        let tie2 = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "sort.md",
            quote: "Tie 2",
            anchoredRevision: rev,
            initialBody: "At 300 B",
            createdAt: Date(timeIntervalSince1970: 300)
        )

        // Thread B at t=400.
        let laterThread = try await seedThread(
            in: commentStore,
            libraryID: lib.id,
            relativePath: "sort.md",
            quote: "Later",
            anchoredRevision: rev,
            initialBody: "At 400",
            createdAt: Date(timeIntervalSince1970: 400)
        )

        let expectedTieOrder = [tie1.id, tie2.id].sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        let expectedOrder = [threadWithEarlierReply.id] + expectedTieOrder + [laterThread.id]

        let service = MCPFeedbackService(accessStore: accessStore, commentStore: commentStore)
        let response = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "sort.md", limit: 10, offset: 0)
        )
        XCTAssertEqual(response.totalCount, 4)
        XCTAssertEqual(response.threads.map(\.threadID), expectedOrder)

        // Paging yields identical slice of the deterministic order.
        let page = try await service.getComments(
            MCPGetCommentsRequest(libraryID: lib.id, path: "sort.md", limit: 2, offset: 1)
        )
        XCTAssertEqual(page.threads.map(\.threadID), expectedTieOrder)
        XCTAssertTrue(page.hasMore)
    }
}

/// Holds the comment store's write lock until released. Acquisition gives up instead of blocking,
/// in case an earlier failure left a reply holding the lock.
private final class HeldWriteLock {
    private var descriptor: Int32?

    init(at url: URL) throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let fd = Darwin.open(
                url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, mode_t(0o600)
            )
            if fd >= 0 {
                descriptor = fd
                return
            }
            let code = errno
            guard code == EINTR || code == EWOULDBLOCK, ContinuousClock.now < deadline else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    func release() {
        guard let descriptor else { return }
        self.descriptor = nil
        _ = Darwin.close(descriptor)
    }
}

/// A reply running against a held write lock. Every wait is bounded, and an unfinished task is never awaited.
private struct PendingReply {
    struct TimedOut: Error {
        let waitingFor: String
    }

    private let task: Task<MCPReplyToCommentResponse, any Error>
    private let finished: XCTestExpectation

    init(_ operation: @escaping @Sendable () async throws -> MCPReplyToCommentResponse) {
        let finished = XCTestExpectation(description: "Reply finished")
        self.finished = finished
        task = Task {
            defer { finished.fulfill() }
            return try await operation()
        }
    }

    /// Releases the lock before failing, so a reply stuck behind it can finish.
    func wait(for reachedLock: XCTestExpectation, holding lock: HeldWriteLock) async throws {
        guard await XCTWaiter().fulfillment(of: [reachedLock], timeout: 5) != .completed else { return }
        lock.release()
        task.cancel()
        _ = try? await value()
        throw TimedOut(waitingFor: reachedLock.expectationDescription)
    }

    func value() async throws -> MCPReplyToCommentResponse {
        guard await XCTWaiter().fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            throw TimedOut(waitingFor: finished.expectationDescription)
        }
        return try await task.value
    }
}
