import Darwin
import Foundation
import MCP
import NeonInkCore
import Synchronization
import XCTest

struct RawHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    var bodyText: String {
        String(decoding: body, as: UTF8.self)
    }
}

struct ToolCallOutcome: Sendable {
    let isError: Bool
    let payload: [String: MCP.Value]
    let rawText: String
}

/// Opens a fresh connection and returns its error, or nil when a listener accepts it.
/// An HTTP request can’t tell a stopped service from one that accepts and never answers.
func loopbackConnectionError(port: Int) -> POSIXErrorCode? {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return POSIXErrorCode(rawValue: errno) ?? .EIO }
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    let code = errno
    return result == 0 ? nil : POSIXErrorCode(rawValue: code) ?? .EIO
}

/// Raw HTTP fixture for the app and tool journeys. All requests use an
/// ephemeral listener and synthetic credentials owned by the current test.
final class LoopbackMCPClient: Sendable {
    static let protocolVersion = "2026-07-28"
    static let expectedToolNames: Set<String> = [
        "get_markdown_guide",
        "list_libraries",
        "list_documents",
        "list_tags",
        "search",
        "get_metadata",
        "get_outline",
        "read_document",
        "read_section",
        "get_backlinks",
        "create_document",
        "move_document",
        "update_section",
        "replace_report",
        "request_review",
        "get_comments",
        "reply_to_comment"
    ]

    let endpoint: URL
    let token: String
    let clientName: String
    private let session: URLSession
    private let nextID = Mutex<Int>(1)

    init(port: Int, token: String, clientName: String = "neonink-http-e2e") {
        self.endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!
        self.token = token
        self.clientName = clientName
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    func postRaw(
        method: String,
        toolName: String? = nil,
        params: [String: MCP.Value] = [:],
        authorization: String? = nil,
        includeDefaultAuth: Bool = true,
        protocolVersion: String = LoopbackMCPClient.protocolVersion
    ) async throws -> RawHTTPResponse {
        let id = nextID.withLock { current -> Int in
            let assigned = current
            current += 1
            return assigned
        }

        var mergedParams = params
        mergedParams["_meta"] = .object([
            "io.modelcontextprotocol/protocolVersion": .string(protocolVersion),
            "io.modelcontextprotocol/clientCapabilities": .object([:]),
            "io.modelcontextprotocol/clientInfo": .object([
                "name": .string(clientName),
                "version": .string("1.0.0")
            ])
        ])

        let bodyObject: [String: MCP.Value] = [
            "jsonrpc": .string("2.0"),
            "id": .int(id),
            "method": .string(method),
            "params": .object(mergedParams)
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(method, forHTTPHeaderField: "Mcp-Method")
        if let toolName {
            request.setValue(toolName, forHTTPHeaderField: "Mcp-Name")
        }
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        } else if includeDefaultAuth {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try MCPJSONCodec.encodeCompact(MCP.Value.object(bodyObject))

        let (data, response) = try await session.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        var lowercasedHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            lowercasedHeaders[String(describing: key).lowercased()] = String(describing: value)
        }
        return RawHTTPResponse(statusCode: http.statusCode, headers: lowercasedHeaders, body: data)
    }

    func discover(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [String: MCP.Value] {
        let response = try await postRaw(method: "server/discover")
        XCTAssertEqual(response.statusCode, 200, "server/discover body: \(response.bodyText)", file: file, line: line)
        XCTAssertTrue(
            response.headers["content-type"]?.lowercased().contains("application/json") == true,
            "Expected stateless JSON reply, got headers: \(response.headers)",
            file: file,
            line: line
        )
        XCTAssertNil(response.headers["mcp-session-id"], "2026-07-28 responses must not set Mcp-Session-Id.", file: file, line: line)
        let rpc = try decodeRPCObject(response.body)
        XCTAssertNil(rpc["error"], "Unexpected server/discover RPC error: \(rpc)", file: file, line: line)
        return try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
    }

    func listTools(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [String] {
        let response = try await postRaw(method: "tools/list")
        XCTAssertEqual(response.statusCode, 200, "tools/list body: \(response.bodyText)", file: file, line: line)
        XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)
        let rpc = try decodeRPCObject(response.body)
        XCTAssertNil(rpc["error"], "Unexpected tools/list RPC error: \(rpc)", file: file, line: line)
        let tools = try XCTUnwrap(rpc["result"]?.objectValue?["tools"]?.arrayValue, file: file, line: line)
        return tools.compactMap { $0.objectValue?["name"]?.stringValue }
    }

    func callTool(
        _ name: String,
        arguments: [String: MCP.Value] = [:],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> ToolCallOutcome {
        let response = try await postRaw(
            method: "tools/call",
            toolName: name,
            params: [
                "name": .string(name),
                "arguments": .object(arguments)
            ]
        )
        XCTAssertEqual(
            response.statusCode,
            200,
            "tools/call(\(name)) returned HTTP \(response.statusCode): \(response.bodyText)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            response.headers["content-type"]?.lowercased().contains("application/json") == true,
            "Expected JSON content-type for \(name), got \(response.headers)",
            file: file,
            line: line
        )
        XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)

        let rpc = try decodeRPCObject(response.body)
        XCTAssertNil(rpc["error"], "Unexpected JSON-RPC error for \(name): \(rpc)", file: file, line: line)
        let result = try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
        let isError = result["isError"]?.boolValue ?? false
        let text = try XCTUnwrap(
            result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue,
            "Missing text content for \(name): \(result)",
            file: file,
            line: line
        )
        let decoded = try JSONDecoder().decode(MCP.Value.self, from: Data(text.utf8))
        let payload = try XCTUnwrap(decoded.objectValue, "Tool payload for \(name) was not JSON object: \(text)", file: file, line: line)
        return ToolCallOutcome(
            isError: isError,
            payload: payload,
            rawText: text
        )
    }

    private func decodeRPCObject(_ data: Data) throws -> [String: MCP.Value] {
        let decoded = try JSONDecoder().decode(MCP.Value.self, from: data)
        return try XCTUnwrap(decoded.objectValue)
    }

    static func makeBearerToken() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: .min ... .max, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
