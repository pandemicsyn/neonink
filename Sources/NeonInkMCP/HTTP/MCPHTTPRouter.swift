import Foundation
import MCP
import NeonInkCore

/// Authenticated, 2026-07-28-only Streamable HTTP router for Neon Ink's embedded MCP service.
///
/// Enforces exact `/mcp` routing, loopback `Host` and `Origin` checks for the active port,
/// duplicate-header rejection, constant-time Bearer token authentication on every HTTP method,
/// bounded JSON nesting depth, and strict `2026-07-28` stateless MCP protocol enforcement over
/// a single shared `StatelessHTTPServerTransport`.
actor MCPHTTPRouter {
    static let endpointPath = "/mcp"
    static let librariesResourceURI = NeonInkMCPTools.librariesResourceURI
    static let defaultMaxSubscriptionStreams = 16
    static let defaultMaxBufferedSubscriptionChunks = 256
    static let defaultKeepAliveInterval: Duration = .seconds(15)
    static let maxJSONDepth = 32

    private static let supportedProtocolVersion = MCPServerConfiguration.protocolVersion
    private static let maxClientNameScalars = 64
    private static let maxClientNameUTF8Bytes = 64

    private static let knownHTTPMethods: Set<String> = [
        "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"
    ]

    private static let knownRPCMethods: Set<String> = [
        DiscoverServer.name,
        ListTools.name,
        CallTool.name,
        ListResources.name,
        ListResourceTemplates.name,
        ReadResource.name,
        OpenSubscriptionStream.name,
        CancelledNotification.name,
        Initialize.name,
        Ping.name,
        SubscribeToResource.name,
        UnsubscribeFromResource.name,
        InitializedNotification.name
    ]

    private let depthLimit: Int
    private let expectedToken: String
    private let desktopToken: String?
    private let onEvent: MCPHTTPObserver
    private let maxSubscriptionStreams: Int
    private let maxBufferedSubscriptionChunks: Int
    private let serverFactory: @Sendable () async throws -> MCP.Server
    private let statelessTransport: StatelessHTTPServerTransport

    private var statelessServer: MCP.Server?
    private var statelessStartup: Task<MCP.Server, any Error>?
    private var shutdown: Task<Void, Never>?
    private var isStopped: Bool { shutdown != nil }

    private var nextSubscriptionToken: UInt64 = 0
    private var activeSubscriptions: Set<UInt64> = []
    private var pendingSubscriptionStreams = 0

    init(
        handler: any MCPToolHandler,
        limits: MCPInputLimits = .default,
        token: String,
        desktopToken: String? = nil,
        onEvent: @escaping MCPHTTPObserver
    ) {
        self.init(
            token: token,
            desktopToken: desktopToken,
            onEvent: onEvent,
            depthLimit: limits.maxJSONDepth,
            maxSubscriptionStreams: Self.defaultMaxSubscriptionStreams,
            maxBufferedSubscriptionChunks: Self.defaultMaxBufferedSubscriptionChunks,
            keepAliveInterval: Self.defaultKeepAliveInterval,
            serverFactory: {
                try await NeonInkMCPTools.makeServer(handler: handler, configuration: .init(limits: limits))
            }
        )
    }

    init(
        token: String,
        desktopToken: String? = nil,
        onEvent: @escaping MCPHTTPObserver,
        depthLimit: Int = maxJSONDepth,
        maxSubscriptionStreams: Int = defaultMaxSubscriptionStreams,
        maxBufferedSubscriptionChunks: Int = defaultMaxBufferedSubscriptionChunks,
        keepAliveInterval: Duration? = defaultKeepAliveInterval,
        serverFactory: @escaping @Sendable () async throws -> MCP.Server
    ) {
        self.depthLimit = min(Self.maxJSONDepth, depthLimit)
        self.expectedToken = token
        self.desktopToken = desktopToken
        self.onEvent = onEvent
        self.maxSubscriptionStreams = max(1, maxSubscriptionStreams)
        self.maxBufferedSubscriptionChunks = max(1, maxBufferedSubscriptionChunks)
        self.serverFactory = serverFactory
        // Keep only the SDK's built-in synchronous validators on the transport so
        // request validation runs without actor suspension or reentrancy.
        self.statelessTransport = StatelessHTTPServerTransport(
            validators: [
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator()
            ],
            keepAliveInterval: keepAliveInterval
        )
    }

    func handle(_ request: MCP.HTTPRequest, port: Int) async -> MCP.HTTPResponse {
        let started = ContinuousClock.now
        var usedGeneralToken = false
        let httpMethod = Self.normalizedHTTPMethod(request.method)

        if let securityRejection = validateRequestSecurity(request, port: port, usedGeneralToken: &usedGeneralToken) {
            onEvent(.request(method: httpMethod, tool: nil, client: nil, status: securityRejection.statusCode,
                             setup: securityRejection.statusCode == 401 ? .rejected(started) : nil))
            return securityRejection
        }

        guard httpMethod == "POST" else {
            let response = await dispatch(request)
            onEvent(.request(method: httpMethod, tool: nil, client: nil, status: response.statusCode))
            return response
        }

        if let body = request.body, !body.isEmpty {
            do {
                try MCPJSONCodec.validateDepth(in: body, maxDepth: depthLimit)
            } catch {
                let response = MCP.HTTPResponse.error(
                    statusCode: 400,
                    .invalidRequest("JSON nesting depth exceeds maximum allowed limit")
                )
                onEvent(.request(method: httpMethod, tool: nil, client: nil, status: response.statusCode))
                return response
            }
        }

        let metadata = RequestEventMetadata.extract(from: request.body, excludingTokens: [expectedToken, desktopToken].compactMap { $0 })
        let eventMethod = metadata.eventMethod ?? httpMethod

        if let protocolRejection = validateStrictStatelessProtocol(request, requestID: metadata.requestID) {
            let unsupported = request.value(forHeader: HTTPHeaderName.protocolVersion) != Self.supportedProtocolVersion
            onEvent(.request(method: eventMethod, tool: metadata.toolName, client: metadata.clientName, status: protocolRejection.statusCode,
                             setup: usedGeneralToken && unsupported ? .unsupportedVersion(started) : nil))
            return protocolRejection
        }

        if isStopped {
            let response = await dispatch(request)
            onEvent(.request(method: eventMethod, tool: metadata.toolName, client: metadata.clientName, status: response.statusCode))
            return response
        }

        var reservedSubscriptionSlot = false
        if metadata.isSubscriptionListen {
            guard activeSubscriptions.count + pendingSubscriptionStreams < maxSubscriptionStreams else {
                let response = MCP.HTTPResponse.error(
                    statusCode: 503,
                    .internalError("Service Unavailable: Too many active subscription streams"),
                    id: metadata.requestID
                )
                onEvent(.request(method: eventMethod, tool: nil, client: metadata.clientName, status: response.statusCode))
                return response
            }
            pendingSubscriptionStreams += 1
            reservedSubscriptionSlot = true
        }
        defer {
            if reservedSubscriptionSlot {
                pendingSubscriptionStreams -= 1
            }
        }

        do {
            _ = try await ensureStatelessServer()
        } catch {
            let response: MCP.HTTPResponse
            if isStopped {
                response = await dispatch(request)
            } else {
                response = MCP.HTTPResponse.error(
                    statusCode: 500,
                    .internalError("Internal server error"),
                    id: metadata.requestID
                )
            }
            onEvent(.request(method: eventMethod, tool: metadata.toolName, client: metadata.clientName, status: response.statusCode))
            return response
        }

        let response = await dispatch(request)

        if metadata.isSubscriptionListen, response.statusCode == 200, case .stream(let events) = response.body {
            if isStopped {
                var copy = response
                copy.body = .stream(AsyncThrowingStream { $0.finish() })
                onEvent(.request(method: eventMethod, tool: nil, client: metadata.clientName, status: response.statusCode))
                return copy
            }

            nextSubscriptionToken &+= 1
            let subscriptionToken = nextSubscriptionToken
            activeSubscriptions.insert(subscriptionToken)

            onEvent(.request(method: eventMethod, tool: nil, client: metadata.clientName, status: response.statusCode))
            onEvent(.subscriptions(activeSubscriptions.count))

            var trackedResponse = response
            trackedResponse.body = .stream(
                Self.boundedTrackedStream(events, capacity: maxBufferedSubscriptionChunks) { [weak self] in
                    await self?.subscriptionEnded(subscriptionToken)
                }
            )
            return trackedResponse
        }

        var outcome: MCPToolOutcome?
        var setup: MCPSetupObservation?
        if response.statusCode == 200, case .data(let data) = response.body {
            let receipt = MCPToolOutcome.inspect(data)
            if metadata.toolName != nil { outcome = receipt.outcome }
            if usedGeneralToken, receipt.success { setup = .succeeded(started, Date()) }
        }
        onEvent(.request(
            method: eventMethod, tool: metadata.toolName, client: metadata.clientName,
            status: response.statusCode, outcome: outcome, setup: setup
        ))
        return response
    }

    private func dispatch(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        // During teardown the transport can still accept exchanges. Wait for
        // disconnect so SDK validators still run but no new request is served.
        if let shutdown { await shutdown.value }
        return await statelessTransport.handleRequest(request)
    }

    func stop() async {
        if let shutdown {
            await shutdown.value
            return
        }

        let pendingStartup = statelessStartup
        let server = statelessServer
        statelessStartup = nil
        statelessServer = nil
        pendingStartup?.cancel()
        let task = Task { [statelessTransport] in
            if let pendingStartup, let startedServer = try? await pendingStartup.value {
                await startedServer.stop()
            }
            await server?.stop()
            await statelessTransport.disconnect()
        }
        shutdown = task
        if !activeSubscriptions.isEmpty {
            activeSubscriptions.removeAll()
            onEvent(.subscriptions(0))
        }
        await task.value
    }

    func notifyLibrariesChanged() async {
        guard !isStopped, let server = statelessServer else {
            return
        }
        let notify: @Sendable (MCP.Server) async throws -> Void = NeonInkMCPTools.notifyLibrariesUpdated(on:)
        try? await notify(server)
    }

    // MARK: - Server Lifecycle

    private func ensureStatelessServer() async throws -> MCP.Server {
        if let statelessServer {
            return statelessServer
        }
        if isStopped {
            throw MCPError.connectionClosed
        }
        if let existingStartup = statelessStartup {
            return try await existingStartup.value
        }

        let factory = serverFactory
        let transport = statelessTransport
        let startup = Task<MCP.Server, any Error> {
            let server = try await factory()
            do {
                try Task.checkCancellation()
                try await server.start(transport: transport)
            } catch {
                await server.stop()
                throw error
            }
            return server
        }
        statelessStartup = startup

        do {
            let server = try await startup.value
            // Shutdown takes ownership of any server created during startup.
            guard !isStopped else { throw MCPError.connectionClosed }
            statelessServer = server
            if statelessStartup == startup {
                statelessStartup = nil
            }
            return server
        } catch {
            if statelessStartup == startup {
                statelessStartup = nil
            }
            throw error
        }
    }

    private func subscriptionEnded(_ token: UInt64) {
        guard activeSubscriptions.remove(token) != nil else {
            return
        }
        onEvent(.subscriptions(activeSubscriptions.count))
    }

    // MARK: - Security Validation

    private func validateRequestSecurity(_ request: MCP.HTTPRequest, port: Int, usedGeneralToken: inout Bool) -> MCP.HTTPResponse? {
        if let duplicateResponse = validateNoDuplicateHeaders(request) {
            return duplicateResponse
        }

        guard (1...65535).contains(port) else {
            return .error(statusCode: 421, .invalidRequest("Misdirected Request: Host header not allowed"))
        }
        guard request.value(forHeader: HTTPHeaderName.host) != nil else {
            return .error(statusCode: 400, .invalidRequest("Bad Request: Missing Host header"))
        }
        let originContext = HTTPValidationContext(
            method: request.method.uppercased(),
            sessionID: nil,
            isInitializeRequest: false,
            supportedProtocolVersions: [Self.supportedProtocolVersion]
        )
        if let originRejection = OriginValidator.localhost(port: port).validate(request, context: originContext) {
            return originRejection
        }

        guard let path = request.path else {
            return .error(statusCode: 404, .invalidRequest("Not Found"))
        }
        if path.hasPrefix("\(Self.endpointPath)?") || path.hasPrefix("\(Self.endpointPath)#") {
            return .error(statusCode: 400, .invalidRequest("Bad Request: Query parameters are not allowed"))
        }
        guard path == Self.endpointPath else {
            return .error(statusCode: 404, .invalidRequest("Not Found"))
        }

        return validateBearerToken(request, usedGeneralToken: &usedGeneralToken)
    }

    private func validateNoDuplicateHeaders(_ request: MCP.HTTPRequest) -> MCP.HTTPResponse? {
        // SDK's StatelessHTTPServerTransport already rejects repeated Mcp-Method, Mcp-Name,
        // and Mcp-Param-* headers. Check the security-critical HTTP headers and protocol version here.
        let singleValuedHeaders = [
            HTTPHeaderName.host,
            HTTPHeaderName.origin,
            HTTPHeaderName.authorization,
            HTTPHeaderName.contentType,
            HTTPHeaderName.protocolVersion
        ]
        for header in singleValuedHeaders {
            let values = request.values(forHeader: header)
            if values.count > 1 || values.first?.contains(",") == true {
                if header == HTTPHeaderName.protocolVersion {
                    return .error(statusCode: 400, .headerMismatch("Duplicate \(header) header"))
                }
                return .error(statusCode: 400, .invalidRequest("Bad Request: Duplicate \(header) header"))
            }
        }
        return nil
    }

    private func validateStrictStatelessProtocol(
        _ request: MCP.HTTPRequest,
        requestID: ID?
    ) -> MCP.HTTPResponse? {
        if request.value(forHeader: HTTPHeaderName.sessionID) != nil {
            return .error(
                statusCode: 400,
                .invalidRequest("Legacy MCP-Session-Id is not supported"),
                id: requestID
            )
        }

        guard let version = request.value(forHeader: HTTPHeaderName.protocolVersion) else {
            return .error(
                statusCode: 400,
                .unsupportedProtocolVersion(supported: [Self.supportedProtocolVersion], requested: nil),
                id: requestID
            )
        }

        guard version == Self.supportedProtocolVersion else {
            return .error(
                statusCode: 400,
                .unsupportedProtocolVersion(
                    supported: [Self.supportedProtocolVersion],
                    requested: Self.safeProtocolVersionEcho(version)
                ),
                id: requestID
            )
        }

        return nil
    }

    private func validateBearerToken(_ request: MCP.HTTPRequest, usedGeneralToken: inout Bool) -> MCP.HTTPResponse? {
        guard !expectedToken.isEmpty, !expectedToken.contains(where: \.isWhitespace) else {
            return Self.unauthorizedResponse(error: nil)
        }
        guard let header = request.value(forHeader: HTTPHeaderName.authorization) else {
            return Self.unauthorizedResponse(error: nil)
        }

        let parts = header.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2,
              String(parts[0]).caseInsensitiveCompare("Bearer") == .orderedSame
        else {
            return Self.unauthorizedResponse(error: nil)
        }

        let presented = String(parts[1])
        let general = Self.constantTimeEquals(presented, expectedToken)
        let desktop = desktopToken.map { Self.constantTimeEquals(presented, $0) } ?? false
        guard !presented.isEmpty,
              !presented.contains(where: \.isWhitespace),
              general || desktop
        else {
            return Self.unauthorizedResponse(error: "invalid_token")
        }

        usedGeneralToken = general && !desktop
        return nil
    }

    private static func unauthorizedResponse(error: String?) -> MCP.HTTPResponse {
        let challenge = error.map { "Bearer error=\"\($0)\"" } ?? "Bearer"
        return .error(
            statusCode: 401,
            .invalidRequest("Unauthorized"),
            headers: [HTTPHeaderName.wwwAuthenticate: challenge]
        )
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        let maxLength = max(lhsBytes.count, rhsBytes.count)
        var diff: UInt8 = lhsBytes.count == rhsBytes.count ? 0 : 1
        for index in 0..<maxLength {
            let a: UInt8 = index < lhsBytes.count ? lhsBytes[index] : 0
            let b: UInt8 = index < rhsBytes.count ? rhsBytes[index] : 0
            diff |= a ^ b
        }
        return diff == 0
    }

    // MARK: - Bounded Stream Tracking

    private nonisolated static func boundedTrackedStream(
        _ events: AsyncThrowingStream<Data, any Swift.Error>,
        capacity: Int,
        onEnd: @escaping @Sendable () async -> Void
    ) -> AsyncThrowingStream<Data, any Swift.Error> {
        let (forwarded, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream(
            bufferingPolicy: .bufferingOldest(capacity)
        )
        let forwarding = Task {
            do {
                for try await chunk in events {
                    switch continuation.yield(chunk) {
                    case .enqueued:
                        break
                    case .dropped:
                        // Close the stream on overflow rather than silently dropping
                        // an acknowledgement or partial SSE event sequence.
                        continuation.finish()
                        await onEnd()
                        return
                    case .terminated:
                        await onEnd()
                        return
                    @unknown default:
                        break
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in
            forwarding.cancel()
        }
        return forwarded
    }

    // MARK: - Sanitized Event Helpers

    private static func normalizedHTTPMethod(_ method: String) -> String {
        let uppercased = method.uppercased()
        return knownHTTPMethods.contains(uppercased) ? uppercased : "OTHER"
    }

    fileprivate static func allowlistedRPCMethod(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return knownRPCMethods.contains(raw) ? raw : "unknown"
    }

    fileprivate static func sanitizedClientName(_ raw: String?, excludingTokens: [String]) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if excludingTokens.contains(where: { !$0.isEmpty && trimmed.contains($0) }) {
            return nil
        }

        // Exclude path-like or URI-like metadata before scalar truncation.
        if trimmed.hasPrefix("~")
            || trimmed.contains("/")
            || trimmed.contains("\\")
            || trimmed.contains("..")
            || trimmed.contains("://") {
            return nil
        }

        var scalars = String.UnicodeScalarView()
        var scalarCount = 0
        var utf8ByteCount = 0

        for scalar in trimmed.unicodeScalars {
            if isDisallowedClientNameScalar(scalar) {
                continue
            }
            let scalarBytes = scalar.utf8.count
            if scalarCount >= maxClientNameScalars || utf8ByteCount + scalarBytes > maxClientNameUTF8Bytes {
                break
            }
            scalars.append(scalar)
            scalarCount += 1
            utf8ByteCount += scalarBytes
        }

        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if excludingTokens.contains(where: { !$0.isEmpty && cleaned.contains($0) }) {
            return nil
        }
        return cleaned
    }

    private static func isDisallowedClientNameScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
            return true
        default:
            return false
        }
    }

    private static func safeProtocolVersionEcho(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= 16 else { return nil }
        let isVersionShape = raw.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || scalar.value == 0x2D
        }
        return isVersionShape ? raw : nil
    }
}

// MARK: - Sanitized Event Metadata Extraction

private struct RequestEventMetadata: Sendable {
    let requestID: ID?
    let eventMethod: String?
    let toolName: String?
    let clientName: String?
    let isSubscriptionListen: Bool

    private struct Probe: Decodable {
        let id: ID?
        let method: String?
        let toolName: String?
        let clientName: String?

        private enum Keys: String, CodingKey {
            case id
            case method
            case params
            case name
            case meta = "_meta"
            case clientInfo = "io.modelcontextprotocol/clientInfo"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            self.id = try? container.decodeIfPresent(ID.self, forKey: .id)
            let method = try? container.decodeIfPresent(String.self, forKey: .method)
            self.method = method

            let params = try? container.nestedContainer(keyedBy: Keys.self, forKey: .params)
            if method == CallTool.name {
                self.toolName = try? params?.decodeIfPresent(String.self, forKey: .name)
            } else {
                self.toolName = nil
            }

            let meta = try? params?.nestedContainer(keyedBy: Keys.self, forKey: .meta)
            let clientInfo = try? meta?.nestedContainer(keyedBy: Keys.self, forKey: .clientInfo)
            self.clientName = try? clientInfo?.decodeIfPresent(String.self, forKey: .name)
        }
    }

    static func extract(from body: Data?, excludingTokens: [String]) -> RequestEventMetadata {
        guard let body, !body.isEmpty,
              let probe = try? JSONDecoder().decode(Probe.self, from: body)
        else {
            return RequestEventMetadata(
                requestID: nil,
                eventMethod: nil,
                toolName: nil,
                clientName: nil,
                isSubscriptionListen: false
            )
        }

        let allowlistedTool = probe.toolName.flatMap { MCPToolName(rawValue: $0)?.rawValue }
        return RequestEventMetadata(
            requestID: probe.id,
            eventMethod: MCPHTTPRouter.allowlistedRPCMethod(probe.method),
            toolName: allowlistedTool,
            clientName: MCPHTTPRouter.sanitizedClientName(probe.clientName, excludingTokens: excludingTokens),
            isSubscriptionListen: probe.method == OpenSubscriptionStream.name
        )
    }
}
