import Foundation
import NeonInkCore

/// Injectable, strongly typed handler for all Neon Ink MCP tool operations.
///
/// The MCP tool layer validates argument keys, types, relative path structure,
/// UTF-8 byte limits, SHA-256 revision syntax, and default write preview behavior
/// before invoking these methods.
public protocol MCPToolHandler: Sendable {
    func listLibraries(_ request: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse
    func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse
    func listTags(_ request: MCPListTagsRequest) async throws -> MCPListTagsResponse
    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse
    func researchWeb(libraryID: UUID, query: String, objective: String) async throws -> MCPResearchResponse
    func getMetadata(_ request: MCPGetMetadataRequest) async throws -> MCPGetMetadataResponse
    func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse
    func readDocument(_ request: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse
    func readSection(_ request: MCPReadSectionRequest) async throws -> MCPReadSectionResponse
    func getBacklinks(_ request: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse
    func createDocument(_ request: MCPCreateDocumentRequest) async throws -> MCPWriteResponse
    func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse
    func replaceReport(_ request: MCPReplaceReportRequest) async throws -> MCPWriteResponse
    func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse
    func getComments(_ request: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse
    func replyToComment(_ request: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse
}

public extension MCPToolHandler {
    func researchWeb(libraryID: UUID, query: String, objective: String) async throws -> MCPResearchResponse {
        throw MCPToolExecutionError(code: .serviceUnavailable, message: "Web research is unavailable.")
    }
}
