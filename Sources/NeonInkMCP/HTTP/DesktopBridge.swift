import Foundation
import MCP
import NeonInkCore

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One stdio connection. Keep framing, writes and request bookkeeping serialized
/// while allowing independent HTTP exchanges to complete in any order.
public actor DesktopBridge {
    private typealias Object = [String: Any]
    private let connection: @Sendable () throws -> (Int, String)
    private let output: @Sendable (Data) -> Void
    private let send: @Sendable (URLRequest) async throws -> (Data, Int)
    private var pending: [ID: Task<Void, Never>] = [:]
    private var line = Data()
    private var dropping = false
    private let limit = MCPInputLimits.default.maxMessageBytes
    private static let version = MCPServerConfiguration.protocolVersion

    public init(connection: @escaping @Sendable () throws -> (Int, String) = { try DesktopEndpoint.connection() },
                output: @escaping @Sendable (Data) -> Void = { try? FileHandle.standardOutput.write(contentsOf: $0) },
                send: @escaping @Sendable (URLRequest) async throws -> (Data, Int) = DesktopBridge.post) {
        self.connection = connection
        self.output = output
        self.send = send
    }

    public static func post(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.data(for: request)
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    public func run() async {
        while true {
            let chunk = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: FileHandle.standardInput.availableData)
                }
            }
            if chunk.isEmpty { break }
            receive(chunk)
        }
        finish()
    }

    public func finish() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        line.removeAll()
    }

    public func receive(_ data: Data) {
        var rest = data[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            if !dropping {
                if line.count + rest.distance(from: rest.startIndex, to: end) > limit {
                    dropping = true
                    line.removeAll()
                    fail(nil, -32600, "Reduce the request size.")
                } else {
                    line.append(rest[..<end])
                }
            }
            guard end != rest.endIndex else { return }
            if !dropping { handle(line) }
            line = Data()
            dropping = false
            rest = rest[rest.index(after: end)...]
        }
    }

    private func emit(_ message: Object) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(10)
        output(data)
    }

    private func fail(_ id: Any?, _ code: Int, _ message: String) {
        emit(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]])
    }

    private func identifier(_ value: Any?) -> ID? {
        if let string = value as? String { return .string(string) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let int = number as? Int {
            return .number(int)
        }
        return nil
    }

    private func handle(_ data: Data) {
        guard (try? MCPJSONCodec.validateDepth(in: data, maxDepth: MCPHTTPRouter.maxJSONDepth)) != nil,
              let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        else { return fail(nil, -32700, "Invalid JSON.") }
        guard let rpc = json as? Object, rpc["jsonrpc"] as? String == "2.0", let method = rpc["method"] as? String
        else { return fail(nil, -32600, "Invalid request.") }
        var params = rpc["params"] as? Object ?? [:]
        guard let raw = rpc["id"] else {
            if method == "notifications/cancelled", let id = identifier(params["requestId"]) {
                pending.removeValue(forKey: id)?.cancel()
            }
            return
        }
        guard let id = identifier(raw), pending[id] == nil else { return fail(nil, -32600, "Invalid or duplicate request ID.") }
        guard rpc["params"] == nil || rpc["params"] is Object else { return fail(raw, -32602, "Invalid parameters.") }
        let declaredVersion = (params["_meta"] as? Object)?["io.modelcontextprotocol/protocolVersion"]
        if let version = declaredVersion,
           version as? String != Self.version {
            let error: Object = ["code": -32022, "message": "Unsupported protocol version.", "data": ["supported": [Self.version]]]
            return emit(["jsonrpc": "2.0", "id": raw, "error": error])
        }
        let capabilities: Object = ["tools": Object()]
        switch method {
        case "initialize":
            guard let requested = params["protocolVersion"] as? String else { return fail(raw, -32602, "Missing protocol version.") }
            let result: Object = [
                "protocolVersion": Version.handshake.contains(requested) ? requested : Version.latestHandshake,
                "serverInfo": ["name": "Neon Ink", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"],
                "capabilities": capabilities
            ]
            return emit(["jsonrpc": "2.0", "id": raw, "result": result])
        case "ping": return emit(["jsonrpc": "2.0", "id": raw, "result": Object()])
        case "tools/list", "tools/call", "server/discover": break
        default: return fail(raw, -32601, "Method not found.")
        }
        guard pending.count < 16 else { return fail(raw, -32000, "Wait for other requests to finish.") }
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": Self.version,
            "io.modelcontextprotocol/clientCapabilities": Object(),
            "io.modelcontextprotocol/clientInfo": ["name": "Claude Desktop", "version": "1"]
        ] as Object
        let upstream = UUID().uuidString
        let request: Object = ["jsonrpc": "2.0", "method": method, "id": upstream, "params": params]
        guard let body = try? JSONSerialization.data(withJSONObject: request), body.count <= limit else {
            return fail(raw, -32600, "Reduce the request size.")
        }
        var name: String?
        if method == "tools/call" {
            guard let tool = params["name"] as? String, !tool.isEmpty, tool.utf8.count <= 128,
                  tool.utf8.allSatisfy({ (33...126).contains($0) }) else { return fail(raw, -32602, "Invalid tool name.") }
            name = tool
        }
        let legacy = declaredVersion == nil && method != "server/discover"
        pending[id] = Task {
            await forward(id: id, method: method, name: name, body: body, upstream: upstream, legacy: legacy)
        }
    }

    private func forward(id: ID, method: String, name: String?, body: Data, upstream: String, legacy: Bool) async {
        defer { if !Task.isCancelled { pending[id] = nil } }
        let raw: Any
        switch id {
        case .number(let number): raw = number
        case .string(let string): raw = string
        }
        let unavailable = "Open Neon Ink and resume access in Settings → Agents. If needed, reconnect Claude Desktop."
        let reconnect = "Reconnect Claude Desktop in Neon Ink → Settings → Agents."
        let unknown = "The connection was interrupted. Check whether the change was saved before trying again."
        guard !Task.isCancelled else { return }
        guard let (port, token) = try? connection(), (1024...65535).contains(port),
              KeychainMCPTokenStore.isValidHeaderSafeToken(token) else { return fail(raw, -32000, unavailable) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.allHTTPHeaderFields = [
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer " + token, "MCP-Protocol-Version": Self.version, "Mcp-Method": method
        ]
        if let name { request.setValue(name, forHTTPHeaderField: "Mcp-Name") }
        do {
            try Task.checkCancellation()
            let (data, status) = try await send(request)
            guard !Task.isCancelled else { return }
            if status == 401 || status == 403 { return fail(raw, -32000, reconnect) }
            if status == 413 { return fail(raw, -32600, "Reduce the request size.") }
            guard var response = try JSONSerialization.jsonObject(with: data) as? Object,
                  response["jsonrpc"] as? String == "2.0", response["id"] as? String == upstream,
                  response["error"] is Object || (status == 200 && response["result"] is Object)
            else { throw URLError(.badServerResponse) }
            response["id"] = raw
            if var result = response["result"] as? Object {
                if method == "server/discover" { result["capabilities"] = ["tools": Object()] }
                if legacy {
                    result.removeValue(forKey: "resultType")
                    result.removeValue(forKey: "ttlMs")
                    result.removeValue(forKey: "cacheScope")
                }
                response["result"] = result
            }
            emit(response)
        } catch {
            guard !Task.isCancelled else { return }
            let failedToConnect = (error as? URLError)?.code == .cannotConnectToHost
            fail(raw, -32000, name == nil || failedToConnect ? unavailable : unknown)
        }
    }
}
