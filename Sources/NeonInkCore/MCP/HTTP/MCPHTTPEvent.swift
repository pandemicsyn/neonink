import Foundation

/// Activity for this app session. Never include arguments, request bodies, paths,
/// credentials, or session identifiers in these events.
public enum MCPHTTPEvent: Sendable, Equatable {
    case request(method: String, tool: String?, client: String?, status: Int)
    case subscriptions(Int)
}

public typealias MCPHTTPObserver = @Sendable (MCPHTTPEvent) -> Void
