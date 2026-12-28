import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import Synchronization
import XCTest

func sampleSectionID() throws -> String {
    let parsed = try MCPMarkdownSectionParser.parse(data: Data("# Sample".utf8), fallbackTitle: "")
    return try XCTUnwrap(parsed.sections.first?.sectionID)
}

final class MCPEventRecorder: Sendable {
    private let events = Mutex<[MCPHTTPEvent]>([])

    var observer: MCPHTTPObserver {
        { [weak self] event in
            self?.events.withLock { $0.append(event) }
        }
    }

    var observations: [MCPSetupObservation?] {
        events.withLock { events in
            events.map { event in
                guard case .request(_, _, _, _, _, let setup) = event else { return nil }
                return setup
            }
        }
    }

    /// Keep activity assertions independent of per-request timing.
    var recorded: [MCPHTTPEvent] {
        events.withLock { events in
            events.map { event in
                guard case .request(let method, let tool, let client, let status, let outcome, _) = event else { return event }
                return .request(method: method, tool: tool, client: client, status: status, outcome: outcome)
            }
        }
    }

    func subscriptionCounts() -> [Int] {
        recorded.compactMap { event in
            if case .subscriptions(let count) = event {
                return count
            }
            return nil
        }
    }
}

func makeStatelessPOST(
    id: Int,
    method: String,
    params: [String: MCP.Value] = [:],
    protocolVersion: String? = MCP.Version.v2026_07_28,
    headerProtocolVersion: String = MCP.Version.v2026_07_28
) throws -> MCP.HTTPRequest {
    var params = params
    if let protocolVersion {
        params["_meta"] = .object([
            MCP.MetaKey.protocolVersion: .string(protocolVersion),
            MCP.MetaKey.clientCapabilities: .object([:])
        ])
    }
    let body: MCP.Value = .object([
        "jsonrpc": .string("2.0"),
        "id": .int(id),
        "method": .string(method),
        "params": .object(params)
    ])
    var headers: [String: String] = [
        MCP.HTTPHeaderName.contentType: "application/json",
        MCP.HTTPHeaderName.accept: "application/json, text/event-stream",
        MCP.HTTPHeaderName.mcpMethod: method,
        MCP.HTTPHeaderName.protocolVersion: headerProtocolVersion
    ]
    let targetName: String? = switch method {
    case MCP.CallTool.name: params["name"]?.stringValue
    case MCP.ReadResource.name: params["uri"]?.stringValue
    default: nil
    }
    if let targetName {
        headers[MCP.HTTPHeaderName.mcpName] = targetName
    }
    return MCP.HTTPRequest(
        method: "POST",
        headers: headers,
        body: try JSONEncoder().encode(body),
        path: "/mcp"
    )
}

func connectClient(
    handler: any MCPToolHandler,
    configuration: MCPServerConfiguration = MCPServerConfiguration(),
    clientName: String = "neonink-mcp-tests",
    mode: MCP.Client.ProtocolMode = .stateless(version: MCP.Version.v2026_07_28)
) async throws -> (MCP.Server, MCP.Client) {
    let server = try await NeonInkMCPTools.makeServer(handler: handler, configuration: configuration)
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = MCP.Client(
        name: clientName,
        version: "1.0.0",
        configuration: MCP.Client.Configuration(protocolMode: mode)
    )
    try await client.connect(transport: clientTransport)
    return (server, client)
}

func decodeToolPayloadText(
    _ result: MCP.CallTool.Result,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> [String: MCP.Value] {
    XCTAssertEqual(result.content.count, 1, file: file, line: line)
    let first = try XCTUnwrap(result.content.first, file: file, line: line)
    guard case .text(let text, _, _) = first else {
        XCTFail("Expected single text content block, got \(first)", file: file, line: line)
        return [:]
    }
    let decoded = try JSONDecoder().decode(MCP.Value.self, from: Data(text.utf8))
    return try XCTUnwrap(decoded.objectValue, file: file, line: line)
}
