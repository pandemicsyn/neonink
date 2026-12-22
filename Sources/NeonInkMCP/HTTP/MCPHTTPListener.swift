import Darwin
import Foundation
import MCP
import NeonInkCore
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

enum MCPHTTPListenerError: Error, Equatable, Sendable, LocalizedError {
    case invalidPort(Int)
    case alreadyRunning(port: Int)
    case portInUse(port: Int)
    case bindFailed(port: Int, reason: String)
    case missingBoundPort

    var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "Invalid TCP port \(port); expected 0...65535."
        case .alreadyRunning(let port):
            return "MCP HTTP listener is already running on port \(port)."
        case .portInUse(let port):
            return "Port \(port) on 127.0.0.1 is already in use."
        case .bindFailed(let port, let reason):
            return "Failed to bind 127.0.0.1:\(port): \(reason)"
        case .missingBoundPort:
            return "Bound socket did not report a valid local port."
        }
    }
}

/// Embedded loopback-only HTTP/1.1 listener for Neon Ink's Streamable HTTP MCP endpoint.
///
/// Responsibilities are strictly transport-level:
/// - Binds exclusively on `127.0.0.1` (never wildcard interfaces).
/// - Enforces bounded request bodies (`MCPInputLimits.default.maxMessageBytes`),
///   connection limits, head/body/idle/write timeouts, supported path filtering, and
///   duplicate sensitive header rejection.
/// - Passes raw header field lines intact in `MCP.HTTPRequest` so the router / MCP SDK
///   layer performs `Host`, `Origin`, `Authorization`, method, and protocol validation.
/// - Flushes SSE chunks immediately with socket-level write backpressure and cancels
///   active handler tasks / SSE streams promptly on client disconnect or `stop()`.
actor MCPHTTPListener {
    struct Configuration: Sendable, Equatable {
        static let `default` = Configuration()

        let maxBodyBytes: Int
        let maxConcurrentConnections: Int
        let requestHeadTimeout: Duration
        let requestBodyTimeout: Duration
        let keepAliveIdleTimeout: Duration
        let writeTimeout: Duration
        let allowedPaths: Set<String>
        let eventLoopThreadCount: Int

        init(
            maxBodyBytes: Int = MCPInputLimits.default.maxMessageBytes,
            maxConcurrentConnections: Int = 64,
            requestHeadTimeout: Duration = .seconds(15),
            requestBodyTimeout: Duration = .seconds(30),
            keepAliveIdleTimeout: Duration = .seconds(60),
            writeTimeout: Duration = .seconds(30),
            allowedPaths: Set<String> = ["/mcp"],
            eventLoopThreadCount: Int = 2
        ) {
            self.maxBodyBytes = max(1, maxBodyBytes)
            self.maxConcurrentConnections = max(1, maxConcurrentConnections)
            self.requestHeadTimeout = requestHeadTimeout > .zero ? requestHeadTimeout : .milliseconds(100)
            self.requestBodyTimeout = requestBodyTimeout > .zero ? requestBodyTimeout : .milliseconds(100)
            self.keepAliveIdleTimeout = keepAliveIdleTimeout > .zero ? keepAliveIdleTimeout : .milliseconds(100)
            self.writeTimeout = writeTimeout > .zero ? writeTimeout : .milliseconds(100)
            self.allowedPaths = allowedPaths
            self.eventLoopThreadCount = max(1, eventLoopThreadCount)
        }
    }

    private struct RunningState: Sendable {
        let boundPort: Int
        let group: MultiThreadedEventLoopGroup
        let serverChannel: NIOAsyncChannel<NIOAsyncChannel<HTTPServerRequestPart, Never>, Never>
        let tracker: ConnectionTracker
        let acceptTask: Task<Void, Never>
    }

    private enum LifecycleState {
        case stopped
        case starting(generation: UInt64, requestedPort: Int, stopRequested: Bool)
        case running(RunningState)
        case stopping(Task<Void, Never>)
    }

    private let configuration: Configuration
    private var state: LifecycleState = .stopped
    private var generation: UInt64 = 0
    private var startSettlementWaiters: [CheckedContinuation<Void, Never>] = []

    init() {
        self.configuration = .default
    }

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    deinit {
        if case .running(let running) = state {
            Task {
                await Self.tearDown(running)
            }
        }
    }

    func start(
        port: Int,
        handler: @escaping @Sendable (MCP.HTTPRequest, Int) async -> MCP.HTTPResponse
    ) async throws -> Int {
        guard (0...65535).contains(port) else {
            throw MCPHTTPListenerError.invalidPort(port)
        }

        // Wait if a prior stop() is still finishing so restart never races on the port.
        while case .stopping(let stopTask) = state {
            await stopTask.value
        }

        switch state {
        case .stopped:
            break
        case .starting(_, let requestedPort, _):
            throw MCPHTTPListenerError.alreadyRunning(port: requestedPort)
        case .running(let running):
            throw MCPHTTPListenerError.alreadyRunning(port: running.boundPort)
        case .stopping:
            throw MCPHTTPListenerError.alreadyRunning(port: port)
        }

        generation &+= 1
        let currentGeneration = generation
        state = .starting(generation: currentGeneration, requestedPort: port, stopRequested: false)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: configuration.eventLoopThreadCount)
        let serverChannel: NIOAsyncChannel<NIOAsyncChannel<HTTPServerRequestPart, Never>, Never>
        do {
            let address = try SocketAddress(ipAddress: "127.0.0.1", port: port)
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(.backlog, value: 256)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
                .childChannelOption(.maxMessagesPerRead, value: 16)
                .childChannelOption(
                    .writeBufferWaterMark,
                    value: ChannelOptions.Types.WriteBufferWaterMark(low: 32 * 1024, high: 64 * 1024)
                )
                .childChannelOption(.recvAllocator, value: AdaptiveRecvByteBufferAllocator())

            serverChannel = try await bootstrap.bind(to: address) { channel in
                // Disable HTTPServerPipelineHandler's read suppression so EVFILT_READ stays
                // armed on Darwin (where NIO's early-EOF EVFILT_EXCEPT is disabled). This ensures
                // remote peer disconnects fire channelInactive/closeFuture immediately while a
                // handler or SSE stream is active. Request serialization and bounded buffering are
                // enforced by serveConnection's sequential loop and NIOAsyncChannel's watermarks.
                channel.pipeline.configureHTTPServerPipeline(
                    withPipeliningAssistance: false,
                    withErrorHandling: true,
                    withOutboundHeaderValidation: true
                ).flatMapThrowing {
                    try NIOAsyncChannel<HTTPServerRequestPart, Never>(
                        wrappingChannelSynchronously: channel,
                        configuration: .init(
                            backPressureStrategy: .init(lowWatermark: 1, highWatermark: 4)
                        )
                    )
                }
            }
        } catch {
            try? await group.shutdownGracefully()
            settleStartFailure(generation: currentGeneration)
            throw Self.mapBindError(error, port: port)
        }

        // Verify no stop() or task cancellation occurred while bind() was suspended.
        let abortedDuringStart: Bool
        if case .starting(let gen, _, let stopRequested) = state, gen == currentGeneration {
            abortedDuringStart = stopRequested || Task.isCancelled
        } else {
            abortedDuringStart = true
        }

        guard !abortedDuringStart else {
            try? await serverChannel.channel.close().get()
            try? await group.shutdownGracefully()
            settleStartFailure(generation: currentGeneration)
            throw CancellationError()
        }

        guard let boundPort = serverChannel.channel.localAddress?.port, boundPort > 0 else {
            try? await serverChannel.channel.close().get()
            try? await group.shutdownGracefully()
            settleStartFailure(generation: currentGeneration)
            throw MCPHTTPListenerError.missingBoundPort
        }

        let tracker = ConnectionTracker(maxConnections: configuration.maxConcurrentConnections)
        let configurationSnapshot = configuration
        let acceptTask = Task {
            do {
                try await serverChannel.executeThenClose { inbound, _ in
                    await withDiscardingTaskGroup { taskGroup in
                        do {
                            for try await childChannel in inbound {
                                guard tracker.tryRegister(childChannel.channel) else {
                                    childChannel.channel.close(promise: nil)
                                    continue
                                }
                                taskGroup.addTask {
                                    defer { tracker.unregister(childChannel.channel) }
                                    await Self.handleConnection(
                                        childChannel: childChannel,
                                        boundPort: boundPort,
                                        configuration: configurationSnapshot,
                                        handler: handler
                                    )
                                }
                            }
                        } catch {
                            // Listener closed or accept task cancelled.
                        }
                    }
                }
            } catch {
                // Listener closed.
            }
        }

        state = .running(
            RunningState(
                boundPort: boundPort,
                group: group,
                serverChannel: serverChannel,
                tracker: tracker,
                acceptTask: acceptTask
            )
        )
        resumeStartSettlementWaiters()
        return boundPort
    }

    func stop() async {
        switch state {
        case .stopped:
            return
        case .starting(let gen, let requestedPort, _):
            state = .starting(generation: gen, requestedPort: requestedPort, stopRequested: true)
            // The bind path tears down this generation before waking us.
            // Another start may already own the listener when we resume.
            await withCheckedContinuation { continuation in
                startSettlementWaiters.append(continuation)
            }
        case .stopping(let stopTask):
            await stopTask.value
        case .running(let running):
            let stopTask = Task {
                await Self.tearDown(running)
                // No waiter may see a completed stop task still in .stopping.
                // Only this task can leave the state, so a restart cannot be
                // overwritten by either this caller or a concurrent stop.
                state = .stopped
            }
            state = .stopping(stopTask)
            await stopTask.value
        }
    }

    private func settleStartFailure(generation currentGeneration: UInt64) {
        if case .starting(let gen, _, _) = state, gen == currentGeneration {
            state = .stopped
        }
        resumeStartSettlementWaiters()
    }

    private func resumeStartSettlementWaiters() {
        let waiters = startSettlementWaiters
        startSettlementWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private static func tearDown(_ running: RunningState) async {
        let activeChannels = running.tracker.stopAcceptingAndDrain()
        running.serverChannel.channel.close(promise: nil)
        for channel in activeChannels {
            channel.close(promise: nil)
        }
        running.acceptTask.cancel()
        await running.acceptTask.value
        try? await running.group.shutdownGracefully()
    }

    private static func mapBindError(_ error: any Error, port: Int) -> MCPHTTPListenerError {
        if let ioError = error as? IOError, ioError.errnoCode == EADDRINUSE {
            return .portInUse(port: port)
        }
        return .bindFailed(port: port, reason: String(describing: error))
    }
}

// MARK: - Connection Tracking

private final class ConnectionTracker: Sendable {
    private struct Storage {
        var isAccepting: Bool = true
        var channels: [ObjectIdentifier: any Channel] = [:]
    }

    private let maxConnections: Int
    private let storage = Mutex(Storage())

    init(maxConnections: Int) {
        self.maxConnections = maxConnections
    }

    func tryRegister(_ channel: any Channel) -> Bool {
        storage.withLock { state in
            guard state.isAccepting, state.channels.count < maxConnections else {
                return false
            }
            state.channels[ObjectIdentifier(channel)] = channel
            return true
        }
    }

    func unregister(_ channel: any Channel) {
        storage.withLock { state in
            _ = state.channels.removeValue(forKey: ObjectIdentifier(channel))
        }
    }

    func stopAcceptingAndDrain() -> [any Channel] {
        storage.withLock { state in
            state.isAccepting = false
            let active = Array(state.channels.values)
            state.channels.removeAll()
            return active
        }
    }
}

private struct MCPHTTPListenerWriteTimeoutError: Error {}

// MARK: - Connection & HTTP/1.1 Handling

extension MCPHTTPListener {
    /// HTTP-layer security-sensitive single-valued headers. Duplicate occurrences are
    /// rejected at the listener layer before invoking the router. Protocol-specific
    /// headers (such as `MCP-Protocol-Version` or `Mcp-Name`) are passed intact for
    /// the MCP SDK's own `-32020` validation.
    private static let sensitiveSingleValuedHeaders: Set<String> = [
        "host",
        "origin",
        "authorization",
        "content-length",
        "content-type",
        "transfer-encoding"
    ]

    private static func handleConnection(
        childChannel: NIOAsyncChannel<HTTPServerRequestPart, Never>,
        boundPort: Int,
        configuration: Configuration,
        handler: @escaping @Sendable (MCP.HTTPRequest, Int) async -> MCP.HTTPResponse
    ) async {
        do {
            try await childChannel.executeThenClose { inbound, _ in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        // Fires immediately when the remote peer disconnects (TCP FIN/RST)
                        // or when the listener closes the channel during stop().
                        _ = try? await childChannel.channel.closeFuture.getAbandoningOnCancel()
                    }
                    group.addTask {
                        await Self.serveConnection(
                            channel: childChannel.channel,
                            inbound: inbound,
                            boundPort: boundPort,
                            configuration: configuration,
                            handler: handler
                        )
                    }
                    _ = await group.next()
                    group.cancelAll()
                }
            }
        } catch {
            // Channel closed or errored.
        }
    }

    private static func serveConnection(
        channel: any Channel,
        inbound: NIOAsyncChannelInboundStream<HTTPServerRequestPart>,
        boundPort: Int,
        configuration: Configuration,
        handler: @escaping @Sendable (MCP.HTTPRequest, Int) async -> MCP.HTTPResponse
    ) async {
        var iterator = inbound.makeAsyncIterator()
        var handledAnyRequest = false

        while !Task.isCancelled {
            // 1. Wait for next request head (bounded by head/idle timeout).
            let headTimeout = handledAnyRequest
                ? configuration.keepAliveIdleTimeout
                : configuration.requestHeadTimeout
            let headTimer = Task {
                do {
                    try await Task.sleep(for: headTimeout)
                } catch {
                    return
                }
                channel.close(promise: nil)
            }

            let firstPart: HTTPServerRequestPart?
            do {
                firstPart = try await iterator.next()
            } catch {
                headTimer.cancel()
                await headTimer.value
                return
            }
            headTimer.cancel()
            await headTimer.value

            guard let firstPart else { return }
            guard case .head(let requestHead) = firstPart else { return }
            handledAnyRequest = true

            // 2. Inspect headers upfront for Expect / declared Content-Length / early rejections.
            let duplicateSensitiveHeader = Self.findDuplicateSensitiveHeader(in: requestHead.headers)
            let hasConflictingFraming = Self.hasConflictingContentLengthAndTransferEncoding(in: requestHead.headers)
            let declaredContentLength = Self.parseSingleContentLength(in: requestHead.headers)
            let extractedPath = Self.extractSupportedPath(
                from: requestHead.uri,
                allowedPaths: configuration.allowedPaths
            )
            let expectCheck = Self.inspectExpectHeader(in: requestHead.headers)

            if expectCheck == .unsupported {
                _ = await Self.writeResponse(
                    .error(statusCode: 417, .invalidRequest("Expectation Failed")),
                    for: requestHead,
                    on: channel,
                    forceClose: true,
                    writeTimeout: configuration.writeTimeout
                )
                return
            }

            let maxDrainBytes = configuration.maxBodyBytes + 256 * 1024
            var bodyTooLarge = (declaredContentLength ?? 0) > configuration.maxBodyBytes

            // If the client expects 100-continue, reject early on known violations so
            // it does not stall waiting to upload; otherwise send 100 Continue.
            if expectCheck == .continue100 {
                if bodyTooLarge {
                    _ = await Self.writeResponse(
                        .error(statusCode: 413, .invalidRequest("Request body too large")),
                        for: requestHead,
                        on: channel,
                        forceClose: true,
                        writeTimeout: configuration.writeTimeout
                    )
                    return
                }
                if duplicateSensitiveHeader != nil || hasConflictingFraming {
                    _ = await Self.writeResponse(
                        .error(statusCode: 400, .invalidRequest("Duplicate or conflicting sensitive header")),
                        for: requestHead,
                        on: channel,
                        forceClose: true,
                        writeTimeout: configuration.writeTimeout
                    )
                    return
                }
                if extractedPath == nil {
                    _ = await Self.writeResponse(
                        .error(statusCode: 404, .invalidRequest("Not Found")),
                        for: requestHead,
                        on: channel,
                        forceClose: true,
                        writeTimeout: configuration.writeTimeout
                    )
                    return
                }
                let continueHead = HTTPResponseHead(version: .http1_1, status: .continue)
                do {
                    try await Self.writePartWithTimeout(
                        .head(continueHead),
                        on: channel,
                        timeout: configuration.writeTimeout
                    )
                } catch {
                    return
                }
            } else if let declaredContentLength, declaredContentLength > maxDrainBytes {
                // Declared body far exceeds drain window: reject immediately without reading.
                _ = await Self.writeResponse(
                    .error(statusCode: 413, .invalidRequest("Request body too large")),
                    for: requestHead,
                    on: channel,
                    forceClose: true,
                    writeTimeout: configuration.writeTimeout
                )
                return
            }

            // 3. Read request body chunks until `.end` with bounded memory and body read timeout.
            var bodyBuffer = ByteBuffer()
            var discardedBytes = 0
            var reachedEnd = false
            var abortedOversizedRead = false
            let responseClaimed = Mutex(false)

            let bodyTimer = Task {
                do {
                    try await Task.sleep(for: configuration.requestBodyTimeout)
                } catch {
                    return
                }
                let claimed = responseClaimed.withLock { alreadyClaimed -> Bool in
                    if alreadyClaimed { return false }
                    alreadyClaimed = true
                    return true
                }
                guard claimed else { return }
                _ = await Self.writeResponse(
                    .error(statusCode: 408, .invalidRequest("Request Timeout")),
                    for: requestHead,
                    on: channel,
                    forceClose: true,
                    writeTimeout: configuration.writeTimeout
                )
                channel.close(promise: nil)
            }

            do {
                while let part = try await iterator.next() {
                    switch part {
                    case .head:
                        bodyTimer.cancel()
                        await bodyTimer.value
                        return
                    case .body(var chunk):
                        if bodyTooLarge {
                            discardedBytes += chunk.readableBytes
                            if discardedBytes > maxDrainBytes {
                                abortedOversizedRead = true
                            }
                        } else if bodyBuffer.readableBytes + chunk.readableBytes > configuration.maxBodyBytes {
                            bodyTooLarge = true
                            discardedBytes = bodyBuffer.readableBytes + chunk.readableBytes
                            bodyBuffer.clear(minimumCapacity: 0)
                            if discardedBytes > maxDrainBytes {
                                abortedOversizedRead = true
                            }
                        } else {
                            bodyBuffer.writeBuffer(&chunk)
                        }
                    case .end:
                        reachedEnd = true
                    }
                    if reachedEnd || abortedOversizedRead {
                        break
                    }
                }
            } catch {
                bodyTimer.cancel()
                await bodyTimer.value
                return
            }
            bodyTimer.cancel()
            await bodyTimer.value

            let claimed = responseClaimed.withLock { alreadyClaimed -> Bool in
                if alreadyClaimed { return false }
                alreadyClaimed = true
                return true
            }
            guard claimed else { return }

            guard reachedEnd || abortedOversizedRead else {
                // Client disconnected before sending complete request body.
                return
            }

            // 4. Enforce listener-level rejections before calling handler.
            if bodyTooLarge {
                _ = await Self.writeResponse(
                    .error(statusCode: 413, .invalidRequest("Request body too large")),
                    for: requestHead,
                    on: channel,
                    forceClose: true,
                    writeTimeout: configuration.writeTimeout
                )
                return
            }

            if duplicateSensitiveHeader != nil || hasConflictingFraming {
                _ = await Self.writeResponse(
                    .error(statusCode: 400, .invalidRequest("Duplicate or conflicting sensitive header")),
                    for: requestHead,
                    on: channel,
                    forceClose: true,
                    writeTimeout: configuration.writeTimeout
                )
                return
            }

            guard let path = extractedPath else {
                let keepAlive = await Self.writeResponse(
                    .error(statusCode: 404, .invalidRequest("Not Found")),
                    for: requestHead,
                    on: channel,
                    forceClose: false,
                    writeTimeout: configuration.writeTimeout
                )
                if !keepAlive { return }
                continue
            }

            // 5. Build MCP.HTTPRequest with raw header field lines intact and invoke handler.
            let bodyData: Data?
            if bodyBuffer.readableBytes > 0,
               let bytes = bodyBuffer.getBytes(at: bodyBuffer.readerIndex, length: bodyBuffer.readableBytes) {
                bodyData = Data(bytes)
            } else {
                bodyData = nil
            }
            let rawHeaderFields: [(name: String, value: String)] = requestHead.headers.map { ($0.name, $0.value) }
            let mcpRequest = MCP.HTTPRequest(
                method: requestHead.method.rawValue,
                headerFields: rawHeaderFields,
                body: bodyData,
                path: path
            )

            let response = await handler(mcpRequest, boundPort)
            guard !Task.isCancelled else { return }

            // 6. Write HTTP/1.1 response (empty, data, or SSE stream) with keepalive/close handling.
            let keepAlive = await Self.writeResponse(
                response,
                for: requestHead,
                on: channel,
                forceClose: false,
                writeTimeout: configuration.writeTimeout
            )
            if !keepAlive {
                return
            }
        }
    }

    private enum ExpectHeaderState {
        case none
        case continue100
        case unsupported
    }

    private static func inspectExpectHeader(in headers: HTTPHeaders) -> ExpectHeaderState {
        let values = headers[canonicalForm: "expect"]
        guard !values.isEmpty else { return .none }
        for value in values {
            if value.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("100-continue") != .orderedSame {
                return .unsupported
            }
        }
        return .continue100
    }

    private static func findDuplicateSensitiveHeader(in headers: HTTPHeaders) -> String? {
        var seen: Set<String> = []
        for (name, _) in headers {
            let lower = name.lowercased()
            guard sensitiveSingleValuedHeaders.contains(lower) else { continue }
            if !seen.insert(lower).inserted {
                return lower
            }
        }
        return nil
    }

    private static func hasConflictingContentLengthAndTransferEncoding(in headers: HTTPHeaders) -> Bool {
        var hasContentLength = false
        var hasTransferEncoding = false
        for (name, _) in headers {
            let lower = name.lowercased()
            if lower == "content-length" {
                hasContentLength = true
            } else if lower == "transfer-encoding" {
                hasTransferEncoding = true
            }
        }
        return hasContentLength && hasTransferEncoding
    }

    private static func parseSingleContentLength(in headers: HTTPHeaders) -> Int? {
        var parsed: Int?
        for (name, value) in headers where name.lowercased() == "content-length" {
            if parsed != nil {
                return nil
            }
            guard let length = Int(value.trimmingCharacters(in: .whitespaces)), length >= 0 else {
                return nil
            }
            parsed = length
        }
        return parsed
    }

    private static func extractSupportedPath(
        from uri: String,
        allowedPaths: Set<String>
    ) -> String? {
        // Exact origin-form path match only; query strings (e.g. /mcp?token=...) are rejected.
        guard uri.first == "/", !uri.contains("?") else { return nil }
        for byte in uri.utf8 {
            if byte < 0x20 || byte == 0x7F || byte == UInt8(ascii: "#") || byte == UInt8(ascii: "\\") {
                return nil
            }
        }
        guard allowedPaths.contains(uri) else { return nil }
        return uri
    }

    /// Writes `response` to `channel`, flushing immediately for SSE streams and enforcing
    /// socket-level backpressure. Returns `true` if the connection may be kept alive for
    /// a subsequent HTTP/1.1 request, or `false` if the connection must close.
    private static func writeResponse(
        _ response: MCP.HTTPResponse,
        for requestHead: HTTPRequestHead,
        on channel: any Channel,
        forceClose: Bool,
        writeTimeout: Duration
    ) async -> Bool {
        let status = HTTPResponseStatus(statusCode: response.statusCode)
        let isHeadRequest = requestHead.method == .HEAD
        let suppressBody = isHeadRequest || !status.mayHaveResponseBody
        let isHTTP10 = requestHead.version.major == 1 && requestHead.version.minor == 0
        let isStreamBody: Bool
        if case .stream = response.body {
            isStreamBody = true
        } else {
            isStreamBody = false
        }

        let responseRequestedClose = response.headers.contains { key, value in
            key.caseInsensitiveCompare("Connection") == .orderedSame
                && value
                .split(separator: ",")
                .contains {
                    $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("close") == .orderedSame
                }
        }

        let keepAlive = !forceClose
            && !responseRequestedClose
            && requestHead.isKeepAlive
            && !(isStreamBody && isHTTP10)

        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            headers.add(name: name, value: value)
        }

        // Normalize Connection header to match actual connection lifecycle.
        if !keepAlive {
            headers.replaceOrAdd(name: "Connection", value: "close")
        } else if isHTTP10 {
            headers.replaceOrAdd(name: "Connection", value: "keep-alive")
        }

        // Normalize framing headers for RFC 9112 compliance.
        switch response.body {
        case .empty:
            if !status.mayHaveResponseBody {
                headers.remove(name: "Content-Length")
                headers.remove(name: "Transfer-Encoding")
            } else if isHeadRequest {
                headers.remove(name: "Transfer-Encoding")
                if !headers.contains(name: "Content-Length") {
                    headers.replaceOrAdd(name: "Content-Length", value: "0")
                }
            } else {
                headers.remove(name: "Transfer-Encoding")
                headers.replaceOrAdd(name: "Content-Length", value: "0")
            }
        case .data(let data):
            if !status.mayHaveResponseBody {
                headers.remove(name: "Content-Length")
                headers.remove(name: "Transfer-Encoding")
            } else {
                headers.remove(name: "Transfer-Encoding")
                headers.replaceOrAdd(name: "Content-Length", value: String(data.count))
            }
        case .stream:
            headers.remove(name: "Content-Length")
            if suppressBody || isHTTP10 {
                headers.remove(name: "Transfer-Encoding")
            } else {
                headers.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
            }
        }

        let responseHead = HTTPResponseHead(
            version: requestHead.version,
            status: status,
            headers: headers
        )

        do {
            try await Self.writePartWithTimeout(
                .head(responseHead),
                on: channel,
                timeout: writeTimeout
            )

            switch response.body {
            case .empty:
                try await Self.writePartWithTimeout(.end(nil), on: channel, timeout: writeTimeout)
            case .data(let data):
                if !suppressBody, !data.isEmpty {
                    let buffer = ByteBuffer(bytes: data)
                    try await Self.writePartWithTimeout(
                        .body(.byteBuffer(buffer)),
                        on: channel,
                        timeout: writeTimeout
                    )
                }
                try await Self.writePartWithTimeout(.end(nil), on: channel, timeout: writeTimeout)
            case .stream(let events):
                if suppressBody {
                    try await Self.writePartWithTimeout(.end(nil), on: channel, timeout: writeTimeout)
                } else {
                    for try await chunk in events {
                        try Task.checkCancellation()
                        guard !chunk.isEmpty else { continue }
                        let buffer = ByteBuffer(bytes: chunk)
                        try await Self.writePartWithTimeout(
                            .body(.byteBuffer(buffer)),
                            on: channel,
                            timeout: writeTimeout
                        )
                    }
                    try Task.checkCancellation()
                    try await Self.writePartWithTimeout(.end(nil), on: channel, timeout: writeTimeout)
                }
            }
        } catch {
            // Do not send `.end(nil)` on stream error, write failure, timeout, or cancellation
            // so the peer observes a truncated stream rather than a clean EOF.
            channel.close(promise: nil)
            return false
        }

        return keepAlive
    }

    private static func writePartWithTimeout(
        _ part: HTTPServerResponsePart,
        on channel: any Channel,
        timeout: Duration
    ) async throws {
        try Task.checkCancellation()
        let writeFuture: EventLoopFuture<Void> = channel.writeAndFlush(part)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await writeFuture.getAbandoningOnCancel()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                channel.close(promise: nil)
                throw MCPHTTPListenerWriteTimeoutError()
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
