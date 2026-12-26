import Foundation

/// Untrusted web content. A preview neither writes a file nor authorizes a request.
public struct ResearchSource: Equatable, Sendable {
    public let url: URL
    public let title: String
    public let publisher: String?
    public let author: String?
    public let publishedDate: String?
    public let excerpts: [String]
    public let markdown: String?

    public init(
        url: URL, title: String, publisher: String? = nil, author: String? = nil,
        publishedDate: String? = nil, excerpts: [String] = [], markdown: String? = nil
    ) {
        self.url = url
        self.title = title
        self.publisher = publisher
        self.author = author
        self.publishedDate = publishedDate
        self.excerpts = excerpts
        self.markdown = markdown
    }
}

public protocol ArticleExtracting: Sendable {
    func extract(url: URL) async throws -> ResearchSource
}

public enum ResearchRequester: Sendable {
    case reader
    case agent(objective: String)
}

/// The service rechecks the caller's library grant and budget on every paid request.
public protocol WorkspaceResearch: Sendable {
    func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource]
    /// Reader-only URL preview. MCP receives an agent search closure, never this service.
    func preview(url: URL, libraryID: UUID) async throws -> ResearchSource
}
