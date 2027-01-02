import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One stdio connection. Keep framing, writes and request bookkeeping serialized
/// while allowing independent HTTP exchanges to complete in any order.
public actor DesktopBridge {
    /// The Claude Desktop extension has its own pairing. Other apps launch the
    /// same bridge with the shared token and report their own name.
    public enum Client: Sendable {
        case claudeDesktop, configured

        var unavailable: String {
            switch self {
            case .claudeDesktop: "Open Neon Ink and resume access in Settings → Agents. If needed, reconnect Claude Desktop."
            case .configured: "Can’t reach Neon Ink. Open it and check that the server is running in Settings → Agents. If the port changed, set up this app again."
            }
        }

        var missingCredentials: String {
            switch self {
            case .claudeDesktop: unavailable
            case .configured: "Can’t find a Neon Ink sign-in. In Neon Ink, open Settings → Agents → Command Line and choose Save Sign-In. For manual setup, check NEON_INK_MCP_TOKEN."
            }
        }

        var rejected: String {
            switch self {
            case .claudeDesktop: "Reconnect Claude Desktop in Neon Ink → Settings → Agents."
            case .configured: "Neon Ink didn’t accept the token. Choose Save Sign-In in Settings → Agents → Command Line. If you set NEON_INK_MCP_TOKEN, update it and restart this app."
            }
        }
    }

    private enum ID: Hashable {
        // JSON-RPC string IDs compare exactly, without Unicode normalization.
        case string(Data)
        case number(Int)
    }

    private typealias Object = [String: Any]
    // In Ask sessions every call must name a library, even search and list_tags.
    // The app supplies the scoped library list directly, never via list_libraries.
    private let askLibraries: Set<UUID>?
    private static let askTools: Set<String> = [
        "list_documents", "list_tags", "search", "get_metadata", "get_outline",
        "read_document", "read_section", "get_backlinks"
    ]

    private let client: Client
    private var reportedName: String?
    private let connection: @Sendable () throws -> (Int, String)
    private let output: @Sendable (Data) throws -> Void
    private let send: @Sendable (URLRequest) async throws -> (Data, Int)
    private var pending: [ID: Task<Void, Never>] = [:]
    private var line = Data()
    private var dropping = false
    private var ended = false
    private var completion: CheckedContinuation<Void, Never>?
    private let lookup = DispatchQueue(label: "app.neonink.desktop.connection")
    private var lookupQueued: (@Sendable () -> Void)?

    func observeQueuedLookupsForTesting(_ observer: @escaping @Sendable () -> Void) {
        lookupQueued = observer
    }

    private let limit = 4 * 1024 * 1024
    static let version = "2026-07-28"
    static let handshakes = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// A 2 MiB tool payload may appear in both text and structured content,
    /// with JSON escaping in each. Bound the decoded bytes even without a length.
    static let responseLimit = 32 * 1024 * 1024

    public init(client: Client = .claudeDesktop, askLibraries: Set<UUID>? = nil,
                connection: @escaping @Sendable () throws -> (Int, String) = { try DesktopEndpoint.connection() },
                output: @escaping @Sendable (Data) throws -> Void = { try FileHandle.standardOutput.write(contentsOf: $0) },
                send: @escaping @Sendable (URLRequest) async throws -> (Data, Int) = DesktopBridge.post) {
        self.client = client
        self.askLibraries = askLibraries
        self.connection = connection
        self.output = output
        self.send = send
    }

    public static func post(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard response.expectedContentLength <= responseLimit else { throw URLError(.dataLengthExceedsMaximum) }
        let body = try await boundedBody(bytes, limit: responseLimit)
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func boundedBody(_ bytes: some AsyncSequence<UInt8, any Error>, limit: Int) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    public func run() async {
        guard !ended, completion == nil else { return }
        await withCheckedContinuation {
            completion = $0
            readNext()
        }
    }

    /// Only one read at a time. A broken stdout can end run() even while the
    /// peer keeps its stdin pipe open and a blocking read is outstanding.
    private func readNext() {
        DispatchQueue.global().async { [weak self] in
            let chunk = FileHandle.standardInput.availableData
            Task { await self?.consume(chunk) }
        }
    }

    private func consume(_ chunk: Data) {
        guard !chunk.isEmpty else { return finish() }
        receive(chunk)
        if !ended { readNext() }
    }

    public func finish() {
        ended = true
        completion?.resume()
        completion = nil
        for task in pending.values { task.cancel() }
        pending.removeAll()
        line.removeAll()
    }

    public func receive(_ data: Data) {
        var rest = data[...]
        while !ended, !rest.isEmpty {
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
        do { try output(data) } catch { finish() }
    }

    private func fail(_ id: Any?, _ code: Int, _ message: String) {
        emit(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]])
    }

    private func identifier(_ value: Any?) -> ID? {
        if let string = value as? String { return .string(Data(string.utf8)) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let int = number as? Int {
            return .number(int)
        }
        return nil
    }

    private func handle(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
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
        let meta = params["_meta"] as? Object
        let declaredVersion = meta?["io.modelcontextprotocol/protocolVersion"]
        if let version = declaredVersion,
           version as? String != Self.version {
            let error: Object = ["code": -32022, "message": "Unsupported protocol version.", "data": ["supported": [Self.version]]]
            return emit(["jsonrpc": "2.0", "id": raw, "error": error])
        }
        let capabilities: Object = ["tools": Object()]
        switch method {
        case "initialize":
            guard let requested = params["protocolVersion"] as? String else { return fail(raw, -32602, "Missing protocol version.") }
            reportedName = (params["clientInfo"] as? Object)?["name"] as? String
            let result: Object = [
                "protocolVersion": Self.handshakes.contains(requested) ? requested : Self.handshakes[0],
                "serverInfo": ["name": "Neon Ink", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"],
                "instructions": MarkdownGuide.instructions,
                "capabilities": capabilities
            ]
            return emit(["jsonrpc": "2.0", "id": raw, "result": result])
        case "ping": return emit(["jsonrpc": "2.0", "id": raw, "result": Object()])
        case "tools/list", "tools/call", "server/discover": break
        default: return fail(raw, -32601, "Method not found.")
        }
        if let askLibraries, method != "tools/list" {
            guard method == "tools/call", let name = params["name"] as? String, Self.askTools.contains(name),
                  let arguments = params["arguments"] as? Object, let key = arguments["library_id"] as? String,
                  let library = UUID(uuidString: key), askLibraries.contains(library) else {
                return fail(raw, -32602, "Use a read-only tool with a library_id from this conversation.")
            }
        }
        guard pending.count < 16 else { return fail(raw, -32000, "Wait for other requests to finish.") }
        let clientName: String = switch client {
        case .claudeDesktop: "Claude Desktop"
        case .configured: (meta?["io.modelcontextprotocol/clientInfo"] as? Object)?["name"] as? String ?? reportedName ?? "MCP client"
        }
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": Self.version,
            "io.modelcontextprotocol/clientCapabilities": Object(),
            "io.modelcontextprotocol/clientInfo": ["name": clientName, "version": "1"]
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
        case .string(let string): raw = String(decoding: string, as: UTF8.self)
        }
        let unknown = "The connection was interrupted. Check whether the change was saved before trying again."
        // Capture this request's handle before suspending. The client may cancel and reuse
        // its ID while the serial queue waits for another Keychain prompt.
        guard !Task.isCancelled, let task = pending[id] else { return }
        let credentials: (Int, String)? = await withCheckedContinuation { continuation in
            lookup.async { [connection] in
                guard !task.isCancelled else { return continuation.resume(returning: nil) }
                continuation.resume(returning: try? connection())
            }
            lookupQueued?()
        }
        guard !Task.isCancelled else { return }
        guard let (port, token) = credentials, (1024...65535).contains(port),
              KeychainMCPTokenStore.isValidHeaderSafeToken(token) else { return fail(raw, -32000, client.missingCredentials) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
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
            if status == 401 || status == 403 { return fail(raw, -32000, client.rejected) }
            if status == 413 { return fail(raw, -32600, "Reduce the request size.") }
            guard var response = try JSONSerialization.jsonObject(with: data) as? Object,
                  response["jsonrpc"] as? String == "2.0", response["id"] as? String == upstream,
                  response["error"] is Object || (status == 200 && response["result"] is Object)
            else { throw URLError(.badServerResponse) }
            response["id"] = raw
            if var result = response["result"] as? Object {
                if method == "server/discover" { result["capabilities"] = ["tools": Object()] }
                if askLibraries != nil, method == "tools/list" {
                    let tools = result["tools"] as? [Object] ?? []
                    result["tools"] = tools.compactMap { tool -> Object? in
                        guard let name = tool["name"] as? String, Self.askTools.contains(name),
                              var schema = tool["inputSchema"] as? Object else { return nil }
                        var required = schema["required"] as? [String] ?? []
                        if !required.contains("library_id") { required.append("library_id") }
                        schema["required"] = required
                        var scoped = tool
                        scoped["inputSchema"] = schema
                        return scoped
                    }
                }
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
            fail(raw, -32000, name == nil || failedToConnect ? client.unavailable : unknown)
        }
    }
}
