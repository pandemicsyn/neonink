import Foundation

/// Activity for this app session. Never include arguments, request bodies, paths,
/// credentials, or session identifiers in these events.
public enum MCPHTTPEvent: Sendable, Equatable {
    case request(method: String, tool: String?, client: String?, status: Int, outcome: MCPToolOutcome? = nil, setup: MCPSetupObservation? = nil)
    case subscriptions(Int)
}

/// Only general-token requests and unauthenticated attempts are relevant to manual setup.
public enum MCPSetupObservation: Sendable, Equatable {
    case rejected(ContinuousClock.Instant)
    /// The shared token was right, but the client asked for an MCP version `/mcp` doesn't serve.
    case unsupportedVersion(ContinuousClock.Instant)
    case succeeded(ContinuousClock.Instant, Date)
}

/// A successful HTTP response can still carry a failed tool call. Project only
/// the success flags, never the document, diff or client-supplied arguments.
public enum MCPToolOutcome: Sendable, Equatable {
    case previewed, saved, requested, alreadyRequested, failed

    static func inspect(_ data: Data) -> (success: Bool, outcome: Self?) {
        struct Receipt: Decodable {
            struct Result: Decodable {
                struct Flags: Decodable {
                    let preview: Bool?
                    let applied: Bool?
                    let created: Bool?
                }

                let isError: Bool?
                let structuredContent: Flags?
            }

            let result: Result?
        }

        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return (false, nil) }
        guard let result = receipt.result, result.isError != true else { return (false, .failed) }
        guard let flags = result.structuredContent else { return (true, nil) }
        if flags.preview == true { return (true, .previewed) }
        if flags.applied == true { return (true, .saved) }
        if let created = flags.created { return (true, created ? .requested : .alreadyRequested) }
        return (true, nil)
    }
}

public typealias MCPHTTPObserver = @Sendable (MCPHTTPEvent) -> Void
