import Foundation

/// Activity for this app session. Never include arguments, request bodies, paths,
/// credentials, or session identifiers in these events.
public enum MCPHTTPEvent: Sendable, Equatable {
    case request(method: String, tool: String?, client: String?, status: Int, outcome: MCPToolOutcome? = nil)
    case subscriptions(Int)
}

/// A successful HTTP response can still carry a failed tool call. Project only
/// the success flags, never the document, diff or client-supplied arguments.
public enum MCPToolOutcome: Sendable, Equatable {
    case previewed, saved, requested, alreadyRequested, failed

    static func extract(from data: Data) -> Self? {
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

        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return nil }
        guard let result = receipt.result, result.isError != true else { return .failed }
        guard let flags = result.structuredContent else { return nil }
        if flags.preview == true { return .previewed }
        if flags.applied == true { return .saved }
        if let created = flags.created { return created ? .requested : .alreadyRequested }
        return nil
    }
}

public typealias MCPHTTPObserver = @Sendable (MCPHTTPEvent) -> Void
