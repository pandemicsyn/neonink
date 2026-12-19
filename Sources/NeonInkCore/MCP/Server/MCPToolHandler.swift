import Foundation

/// Injectable, strongly typed handler for all M3 MCP tool operations.
///
/// The server protocol layer validates wire framing, JSON-RPC lifecycle, argument types,
/// relative path structure, SHA-256 revision syntax, and default write preview behavior
/// before invoking these methods.
public protocol MCPToolHandler: Sendable {
    func listLibraries(_ request: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse
    func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse
    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse
    func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse
    func readDocument(_ request: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse
    func readSection(_ request: MCPReadSectionRequest) async throws -> MCPReadSectionResponse
    func getBacklinks(_ request: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse
    func createDocument(_ request: MCPCreateDocumentRequest) async throws -> MCPWriteResponse
    func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse
    func replaceReport(_ request: MCPReplaceReportRequest) async throws -> MCPWriteResponse
    func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse
}

/// Phase 1 fail-closed handler used when the standalone `neonink-mcp` binary runs before
/// access, read, write, and review backend services are wired. Never fabricates successes.
public struct MCPUnconfiguredToolHandler: MCPToolHandler, Sendable {
    public let stateURL: URL

    public init(stateURL: URL) {
        self.stateURL = stateURL.standardizedFileURL
    }

    private func unavailableError(for tool: MCPToolName) -> MCPToolExecutionError {
        MCPToolExecutionError(
            code: .serviceUnavailable,
            message: "Tool '\(tool.rawValue)' is not wired to backend library services in this build."
        )
    }

    public func listLibraries(_ request: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse {
        throw unavailableError(for: .listLibraries)
    }

    public func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse {
        throw unavailableError(for: .listDocuments)
    }

    public func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        throw unavailableError(for: .search)
    }

    public func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse {
        throw unavailableError(for: .getOutline)
    }

    public func readDocument(_ request: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse {
        throw unavailableError(for: .readDocument)
    }

    public func readSection(_ request: MCPReadSectionRequest) async throws -> MCPReadSectionResponse {
        throw unavailableError(for: .readSection)
    }

    public func getBacklinks(_ request: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse {
        throw unavailableError(for: .getBacklinks)
    }

    public func createDocument(_ request: MCPCreateDocumentRequest) async throws -> MCPWriteResponse {
        throw unavailableError(for: .createDocument)
    }

    public func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse {
        throw unavailableError(for: .updateSection)
    }

    public func replaceReport(_ request: MCPReplaceReportRequest) async throws -> MCPWriteResponse {
        throw unavailableError(for: .replaceReport)
    }

    public func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse {
        throw unavailableError(for: .requestReview)
    }
}
