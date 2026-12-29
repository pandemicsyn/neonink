import Foundation
import NeonInkDesktop
import Security

enum Credentials {
    /// Used by `neonink mcp` for each request, so a new login works without restarting the client.
    static func connection(port explicitPort: Int? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> (Int, String) {
        guard let port = explicitPort ?? Int(environment["NEON_INK_MCP_PORT"] ?? "7483"), (1024...65535).contains(port) else {
            throw Failure("Set NEON_INK_MCP_PORT to an integer from 1024 to 65535.")
        }
        return try (port, token(port: port, login: false, environment: environment))
    }

    static func token(port: Int, login: Bool, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        if login { return try stdinText(limit: 1024).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let token = forwardedToken(environment) { return token }
        var query = key(port)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            throw Failure("In Neon Ink, open Settings → Agents → Command Line and choose Save Sign-In.", "access_denied")
        }
        guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw Failure("Can’t read the CLI token. Check access to your login keychain.", "access_denied")
        }
        return token
    }

    /// Some clients pass an unset ${VARIABLE} through as written. Treat it as missing and use the saved login.
    static func forwardedToken(_ environment: [String: String]) -> String? {
        guard let token = environment["NEON_INK_MCP_TOKEN"], !token.isEmpty, !token.hasPrefix("${") else { return nil }
        return token
    }

    static func key(_ port: Int) -> [CFString: Any] {
        // A development helper can use the same port as a released app.
        #if DEBUG
            let service = "app.neonink.NeonInk.cli.debug"
        #else
            let service = "app.neonink.NeonInk.cli"
        #endif
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "127.0.0.1:\(port)",
            kSecAttrSynchronizable: false
        ]
    }

    static func tokenAttributes(_ token: String) -> [CFString: Any] {
        [
            kSecValueData: Data(token.utf8),
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable: false
        ]
    }

    static func save(_ token: String?, port: Int) throws {
        let query = key(port)
        if let token {
            let data = tokenAttributes(token)
            var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil)
            }
            if status == errSecSuccess { return }
        } else {
            let status = SecItemDelete(query as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
        }
        throw Failure("Couldn’t update the CLI token. Unlock your login keychain and try again.", "access_denied")
    }
}

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
struct Client {
    let port: Int
    let token: String
    static let version = "2026-07-28"

    func request(_ method: String, tool: String? = nil, arguments: Object = [:]) async throws -> Object {
        guard KeychainMCPTokenStore.isValidHeaderSafeToken(token) else {
            throw Failure("Check your Neon Ink token.", "access_denied")
        }
        var params: Object = ["_meta": [
            "io.modelcontextprotocol/protocolVersion": Self.version,
            "io.modelcontextprotocol/clientCapabilities": Object(),
            "io.modelcontextprotocol/clientInfo": ["name": "neonink-cli", "version": "1"]
        ] as Object]
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.version, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(method, forHTTPHeaderField: "Mcp-Method")
        if let tool {
            guard !tool.isEmpty, tool.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure("Check the tool name.") }
            request.setValue(tool, forHTTPHeaderField: "Mcp-Name")
            params["name"] = tool
            params["arguments"] = arguments
        }
        let id = UUID().uuidString
        request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method, "id": id, "params": params])
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let response: URLResponse
        let data: Data
        do { (data, response) = try await session.data(for: request) }
        catch URLError.cannotConnectToHost { throw Failure("Can’t reach Neon Ink on port \(port). Check Settings → Agents and confirm the server is running.", "service_unavailable") }
        catch { throw Failure("Connection interrupted. The result is unknown. Check whether the operation completed before retrying.", "outcome_unknown") }
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401 || status == 403 { throw Failure("Choose Save Sign-In in Settings → Agents → Command Line. If you set NEON_INK_MCP_TOKEN, check that it’s current.", "access_denied") }
        if status == 413 { throw Failure("Reduce the request size.", "payload_too_large") }
        guard let rpc = try? JSONSerialization.jsonObject(with: data) as? Object else {
            throw Failure("Unexpected response from the local server. Check the port and app version.", "service_unavailable")
        }
        if let error = rpc["error"] as? Object { throw Failure(error["message"] as? String ?? "MCP request failed.", "protocol_error") }
        guard status == 200, rpc["id"] as? String == id, let result = rpc["result"] as? Object else {
            throw Failure("Unexpected MCP response.", "protocol_error")
        }
        guard tool != nil else { return result }
        if result["isError"] as? Bool == true {
            let text = (result["content"] as? [Object])?.first?["text"] as? String ?? ""
            let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object
            let error = payload?["error"] as? Object
            throw Failure(error?["message"] as? String ?? "Tool failed.", error?["code"] as? String ?? "internal_error", revision: error?["current_revision"] as? String)
        }
        return result["structuredContent"] as? Object ?? result
    }

    func call(_ name: String, arguments: Object = [:]) async throws -> Object {
        var args = arguments
        if let library = args["library_id"] as? String, UUID(uuidString: library) == nil {
            let catalog = try await request("tools/call", tool: "list_libraries")
            let matches = (catalog["libraries"] as? [Object] ?? []).filter {
                ($0["display_name"] as? String)?.caseInsensitiveCompare(library) == .orderedSame
            }
            guard matches.count == 1, let id = matches.first?["library_id"] as? String else {
                throw Failure("Use a unique shared library name or a UUID from neonink libraries.", matches.isEmpty ? "not_found" : "invalid_arguments")
            }
            args["library_id"] = id
        }
        return try await request("tools/call", tool: name, arguments: args)
    }
}
