import Foundation
import NeonInkCore
@testable import NeonInkMCP
import Synchronization

/// Test-only injectable fake adapter implementing `MCPToolHandler`.
/// Records the typed requests that tests inspect and returns deterministic synthetic outputs.
final class FakeMCPToolHandler: MCPToolHandler, Sendable {
    struct RecordedCalls: Sendable {
        var listLibraries: [MCPListLibrariesRequest] = []
        var listTags: [MCPListTagsRequest] = []
        var listDocuments: [MCPListDocumentsRequest] = []
        var search: [MCPSearchRequest] = []
        var getMetadata: [MCPGetMetadataRequest] = []
        var readDocument: [MCPReadDocumentRequest] = []
        var getBacklinks: [MCPGetBacklinksRequest] = []
        var createDocument: [MCPCreateDocumentRequest] = []
        var moveDocument: [MCPMoveDocumentRequest] = []
        var updateSection: [MCPUpdateSectionRequest] = []
        var replaceReport: [MCPReplaceReportRequest] = []
        var requestReview: [MCPRequestReviewRequest] = []
        var getComments: [MCPGetCommentsRequest] = []
        var replyToComment: [MCPReplyToCommentRequest] = []
    }

    static let sampleRevisionA = String(repeating: "a", count: 64)
    static let sampleRevisionB = String(repeating: "b", count: 64)
    static let sampleThreadID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    static let sampleMessageID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    static let sampleReplyID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!

    private let state = Mutex<RecordedCalls>(RecordedCalls())
    private let injectedError: (any Error & Sendable)?

    init(
        injectedError: (any Error & Sendable)? = nil
    ) {
        self.injectedError = injectedError
    }

    var recordedCalls: RecordedCalls {
        state.withLock { $0 }
    }

    private func throwIfInjected() throws {
        if let injectedError {
            throw injectedError
        }
    }

    func listLibraries(_ request: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse {
        state.withLock { $0.listLibraries.append(request) }
        try throwIfInjected()
        return MCPListLibrariesResponse(
            libraries: [
                MCPSharedLibrarySummary(
                    libraryID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
                    displayName: "Project Docs",
                    accessLevel: .readWrite
                ),
                MCPSharedLibrarySummary(
                    libraryID: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
                    displayName: "Reference Notes",
                    accessLevel: .readOnly
                )
            ]
        )
    }

    func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse {
        state.withLock { $0.listDocuments.append(request) }
        try throwIfInjected()
        return MCPListDocumentsResponse(
            libraryID: request.libraryID,
            documents: [
                MCPWireDocumentSummary(
                    libraryID: request.libraryID,
                    path: "plans/migration.md",
                    title: "Migration Plan",
                    format: .markdown,
                    sizeBytes: 512,
                    modifiedAt: Date(timeIntervalSince1970: 1_766_140_800),
                    revision: Self.sampleRevisionA
                )
            ],
            totalCount: 1,
            truncated: false
        )
    }

    func listTags(_ request: MCPListTagsRequest) async throws -> MCPListTagsResponse {
        state.withLock { $0.listTags.append(request) }
        return MCPListTagsResponse(tags: [.init(path: "travel", documentCount: 2)], totalCount: 1, truncated: false, incomplete: true)
    }

    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        state.withLock { $0.search.append(request) }
        try throwIfInjected()
        let libraryID = request.libraryID ?? UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        return MCPSearchResponse(
            query: request.query,
            matches: [
                MCPSearchMatch(
                    libraryID: libraryID,
                    libraryName: "Project Docs",
                    path: "plans/migration.md",
                    title: "Migration Plan",
                    format: .markdown,
                    headingPath: ["Migration Plan", "Rollout"],
                    snippet: "Verify rollback steps before switchover.",
                    score: 1.5
                )
            ],
            truncated: false
        )
    }

    func getMetadata(_ request: MCPGetMetadataRequest) async throws -> MCPGetMetadataResponse {
        state.withLock { $0.getMetadata.append(request) }
        try throwIfInjected()
        return MCPGetMetadataResponse(
            libraryID: request.libraryID, path: request.path, format: .markdown, availability: .local,
            title: "Migration Plan", revision: Self.sampleRevisionA, sizeBytes: 120, tags: ["planning"], aliases: []
        )
    }

    func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse {
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        return MCPGetOutlineResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            revision: Self.sampleRevisionA,
            sections: [
                MCPWireOutlineSection(
                    sectionID: "sec:\(Self.sampleRevisionA):0",
                    level: 1,
                    title: "Migration Plan",
                    headingPath: ["Migration Plan"],
                    occurrence: 1,
                    byteRange: MCPByteRange(start: 0, end: 120)
                ),
                MCPWireOutlineSection(
                    sectionID: "sec:\(Self.sampleRevisionA):1",
                    level: 2,
                    title: "Rollout",
                    headingPath: ["Migration Plan", "Rollout"],
                    occurrence: 1,
                    byteRange: MCPByteRange(start: 40, end: 120)
                )
            ]
        )
    }

    func readDocument(_ request: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse {
        state.withLock { $0.readDocument.append(request) }
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        let content = "# Migration Plan\n\n## Rollout\n\nStep 1.\n"
        return MCPReadDocumentResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            revision: Self.sampleRevisionA,
            content: content,
            byteCount: content.utf8.count,
            truncated: false
        )
    }

    func readSection(_ request: MCPReadSectionRequest) async throws -> MCPReadSectionResponse {
        try throwIfInjected()
        let content = "## Rollout\n\nStep 1.\n"
        return MCPReadSectionResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: .markdown,
            revision: Self.sampleRevisionA,
            sectionID: request.sectionID,
            level: 2,
            title: "Rollout",
            headingPath: ["Migration Plan", "Rollout"],
            content: content,
            byteRange: MCPByteRange(start: 40, end: 40 + content.utf8.count)
        )
    }

    func getBacklinks(_ request: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse {
        state.withLock { $0.getBacklinks.append(request) }
        try throwIfInjected()
        return MCPGetBacklinksResponse(
            libraryID: request.libraryID,
            path: request.path,
            backlinks: [
                MCPBacklinkItem(
                    libraryID: request.libraryID,
                    sourcePath: "index.md",
                    sourceTitle: "Index",
                    linkText: "Migration Plan",
                    context: "See [Migration Plan](plans/migration.md)."
                )
            ],
            truncated: false
        )
    }

    func createDocument(_ request: MCPCreateDocumentRequest) async throws -> MCPWriteResponse {
        state.withLock { $0.createDocument.append(request) }
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        return MCPWriteResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            applied: !request.preview,
            preview: request.preview,
            previousRevision: nil,
            resultingRevision: Self.sampleRevisionB,
            diff: "--- /dev/null\n+++ \(request.path)\n+\(request.content)\n",
            byteCount: request.content.utf8.count
        )
    }

    func moveDocument(_ request: MCPMoveDocumentRequest) async throws -> MCPMoveDocumentResponse {
        state.withLock { $0.moveDocument.append(request) }
        try throwIfInjected()
        return MCPMoveDocumentResponse(request: request, previewID: Self.sampleRevisionB, linkChanges: [], skippedCount: 0)
    }

    func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse {
        state.withLock { $0.updateSection.append(request) }
        try throwIfInjected()
        return MCPWriteResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: .markdown,
            applied: !request.preview,
            preview: request.preview,
            previousRevision: Self.sampleRevisionA,
            resultingRevision: Self.sampleRevisionB,
            diff: "--- \(request.path)\n+++ \(request.path)\n@@ -1 +1 @@\n+\(request.content)\n",
            byteCount: request.content.utf8.count
        )
    }

    func replaceReport(_ request: MCPReplaceReportRequest) async throws -> MCPWriteResponse {
        state.withLock { $0.replaceReport.append(request) }
        try throwIfInjected()
        return MCPWriteResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: .html,
            applied: !request.preview,
            preview: request.preview,
            previousRevision: request.expectedRevision,
            resultingRevision: Self.sampleRevisionB,
            diff: "--- \(request.path)\n+++ \(request.path)\n",
            byteCount: request.content.utf8.count
        )
    }

    func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse {
        state.withLock { $0.requestReview.append(request) }
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        return MCPRequestReviewResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            revision: request.expectedRevision,
            created: true,
            status: "pending"
        )
    }

    func getComments(_ request: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse {
        state.withLock { $0.getComments.append(request) }
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        let humanMessage = MCPFeedbackMessage(
            messageID: Self.sampleMessageID,
            author: .human,
            body: "How do we roll back if the migration fails?",
            createdAt: Date(timeIntervalSince1970: 1_766_140_800)
        )
        let thread = MCPFeedbackThread(
            threadID: Self.sampleThreadID,
            anchor: MCPFeedbackAnchor(
                quote: "Switch traffic over in one step.",
                anchoredRevision: Self.sampleRevisionA
            ),
            isResolved: false,
            messages: [humanMessage],
            messageCount: 1,
            messagesTruncated: false
        )
        return MCPGetCommentsResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            revision: Self.sampleRevisionA,
            threads: [thread],
            totalCount: 1,
            limit: request.limit,
            offset: request.offset,
            hasMore: false,
            truncated: false
        )
    }

    func replyToComment(_ request: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse {
        state.withLock { $0.replyToComment.append(request) }
        try throwIfInjected()
        let format = DocumentFormat.from(fileExtension: (request.path as NSString).pathExtension) ?? .markdown
        let humanMessage = MCPFeedbackMessage(
            messageID: Self.sampleMessageID,
            author: .human,
            body: "How do we roll back if the migration fails?",
            createdAt: Date(timeIntervalSince1970: 1_766_140_800)
        )
        let replyMessage = MCPFeedbackMessage(
            messageID: Self.sampleReplyID,
            author: .agent,
            body: request.body,
            createdAt: Date(timeIntervalSince1970: 1_766_140_860)
        )
        let thread = MCPFeedbackThread(
            threadID: request.threadID,
            anchor: MCPFeedbackAnchor(
                quote: "Switch traffic over in one step.",
                anchoredRevision: request.expectedRevision
            ),
            isResolved: false,
            messages: [humanMessage, replyMessage],
            messageCount: 2,
            messagesTruncated: false
        )
        return MCPReplyToCommentResponse(
            libraryID: request.libraryID,
            path: request.path,
            format: format,
            revision: request.expectedRevision,
            thread: thread,
            reply: replyMessage
        )
    }
}
