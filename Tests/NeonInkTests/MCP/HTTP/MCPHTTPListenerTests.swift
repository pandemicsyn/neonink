import Darwin
import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import Synchronization
import XCTest

final class MCPHTTPListenerTests: XCTestCase {
    // MARK: - Helpers

    private func makeEphemeralSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }

    private func mcpURL(port: Int, path: String = "/mcp") -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - Raw Loopback Socket Helper

    private final class RawLoopbackSocket: Sendable {
        let fd: Int32
        private let isClosed = Mutex(false)

        init(port: Int, receiveBufferSize: Int32? = nil, timeoutSeconds: Int = 5) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            if var rcvBuf = receiveBufferSize {
                setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
            }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let result = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else {
                let err = errno
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ECONNREFUSED)
            }
            self.fd = fd
        }

        deinit {
            close()
        }

        func sendAll(_ string: String) throws {
            try sendAll(Data(string.utf8))
        }

        func sendAll(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if n == 0 {
                        throw POSIXError(.EPIPE)
                    }
                    sent += n
                }
            }
        }

        func readAllUntilEOF() throws -> Data {
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = Darwin.recv(fd, &buffer, buffer.count, 0)
                if n > 0 {
                    collected.append(buffer, count: n)
                } else if n == 0 {
                    return collected
                } else if errno == EINTR {
                    continue
                } else if errno == ECONNRESET {
                    return collected
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }

        func readSome(maxBytes: Int = 8192) throws -> Data {
            var buffer = [UInt8](repeating: 0, count: maxBytes)
            while true {
                let n = Darwin.recv(fd, &buffer, buffer.count, 0)
                if n > 0 {
                    return Data(buffer[0..<n])
                } else if n == 0 {
                    return Data()
                } else if errno == EINTR {
                    continue
                } else if errno == ECONNRESET {
                    return Data()
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }

        /// Collects exactly `count` bytes across short reads and leaves the rest unread.
        /// One deadline covers every read, so slow fragments cannot extend the wait.
        func readPrefix(count: Int, timeout: Duration = .seconds(5)) throws -> Data {
            let deadline = ContinuousClock.now + timeout
            var collected = Data()
            while collected.count < count {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw POSIXError(.ETIMEDOUT) }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, Int32((remaining / .milliseconds(1)).rounded(.up)))
                if ready < 0, errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard ready > 0 else { continue }
                let chunk = try readSome(maxBytes: count - collected.count)
                if chunk.isEmpty { break }
                collected.append(chunk)
            }
            return collected
        }

        func readUntilMarker(_ marker: Data) throws -> Data {
            var collected = Data()
            while collected.range(of: marker) == nil {
                let chunk = try readSome()
                if chunk.isEmpty {
                    break
                }
                collected.append(chunk)
            }
            return collected
        }

        func shutdown() {
            isClosed.withLock { closed in
                guard !closed else { return }
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
        }

        func close() {
            isClosed.withLock { closed in
                guard !closed else { return }
                closed = true
                Darwin.close(fd)
            }
        }
    }

    private final class BlockingSocketGate: Sendable {
        private enum State: Sendable {
            case idle
            case open(RawLoopbackSocket)
            case cancelled
        }

        private let state = Mutex<State>(.idle)

        var isCancelled: Bool {
            state.withLock { current in
                if case .cancelled = current {
                    return true
                }
                return false
            }
        }

        func register(_ socket: RawLoopbackSocket) -> Bool {
            state.withLock { current in
                if case .cancelled = current {
                    return false
                }
                current = .open(socket)
                return true
            }
        }

        func clear() {
            state.withLock { current in
                if case .open = current {
                    current = .idle
                }
            }
        }

        func cancelAndTakeSocket() -> RawLoopbackSocket? {
            state.withLock { current in
                let existing: RawLoopbackSocket?
                if case .open(let socket) = current {
                    existing = socket
                } else {
                    existing = nil
                }
                current = .cancelled
                return existing
            }
        }
    }

    private static func withBlockingSocket<T: Sendable>(
        port: Int,
        timeoutSeconds: Int = 3,
        operation: @escaping @Sendable (RawLoopbackSocket) throws -> T
    ) async throws -> T {
        let gate = BlockingSocketGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome: Result<T, any Error>
                    do {
                        if gate.isCancelled {
                            throw CancellationError()
                        }
                        let socket = try RawLoopbackSocket(port: port, timeoutSeconds: timeoutSeconds)
                        defer {
                            gate.clear()
                            socket.close()
                        }
                        guard gate.register(socket) else {
                            throw CancellationError()
                        }
                        outcome = .success(try operation(socket))
                    } catch {
                        outcome = .failure(error)
                    }
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            gate.cancelAndTakeSocket()?.shutdown()
        }
    }

    private func sendRawRequestAndReadAll(port: Int, rawHTTP: String) async throws -> String {
        try await Task.detached {
            let socket = try RawLoopbackSocket(port: port)
            defer { socket.close() }
            try socket.sendAll(rawHTTP)
            let data = try socket.readAllUntilEOF()
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    // MARK: - Basic URLSession POST, Port 0, Raw Headers, Method Forwarding

    func testURLSessionPostAndRawHeadersForwardedIntact() async throws {
        struct Captured: Sendable {
            let method: String
            let path: String?
            let boundPort: Int
            let body: Data?
            let host: String?
            let origin: String?
            let authorization: String?
            let protocolVersion: String?
            let customHeader: String?
        }

        let captured = Mutex<Captured?>(nil)
        let listener = MCPHTTPListener()
        let boundPort = try await listener.start(port: 0) { request, port in
            captured.withLock {
                $0 = Captured(
                    method: request.method,
                    path: request.path,
                    boundPort: port,
                    body: request.body,
                    host: request.value(forHeader: "Host"),
                    origin: request.value(forHeader: "Origin"),
                    authorization: request.value(forHeader: "Authorization"),
                    protocolVersion: request.value(forHeader: "MCP-Protocol-Version"),
                    customHeader: request.value(forHeader: "X-Synthetic-Test")
                )
            }
            let reply = Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8)
            return .data(
                reply,
                statusCode: 200,
                headers: [
                    "Content-Type": "application/json",
                    "X-Listener-Echo": "port-\(port)"
                ]
            )
        }

        XCTAssertGreaterThan(boundPort, 0)

        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: mcpURL(port: boundPort))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2026-07-28", forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue("Bearer synthetic-test-token", forHTTPHeaderField: "Authorization")
        request.setValue("http://127.0.0.1:\(boundPort)", forHTTPHeaderField: "Origin")
        request.setValue("value-123", forHTTPHeaderField: "X-Synthetic-Test")
        let payload = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        request.httpBody = payload

        let (data, response) = try await session.data(for: request)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)

        XCTAssertEqual(httpResponse.statusCode, 200)
        XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "X-Listener-Echo"), "port-\(boundPort)")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#)

        let seen = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.path, "/mcp")
        XCTAssertEqual(seen.boundPort, boundPort)
        XCTAssertEqual(seen.body, payload)
        XCTAssertEqual(seen.host, "127.0.0.1:\(boundPort)")
        XCTAssertEqual(seen.origin, "http://127.0.0.1:\(boundPort)")
        XCTAssertEqual(seen.authorization, "Bearer synthetic-test-token")
        XCTAssertEqual(seen.protocolVersion, "2026-07-28")
        XCTAssertEqual(seen.customHeader, "value-123")

        await listener.stop()
    }

    func testNonPostMethodAndEmptyResponseForwardedToRouter() async throws {
        let receivedMethods = Mutex<[String]>([])
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { request, _ in
            receivedMethods.withLock { $0.append(request.method) }
            if request.method == "GET" {
                return .error(statusCode: 405, .invalidRequest("Method Not Allowed"), headers: ["Allow": "POST"])
            }
            return .accepted(headers: ["X-Accepted": "yes"])
        }

        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }

        var getRequest = URLRequest(url: mcpURL(port: port))
        getRequest.httpMethod = "GET"
        let (_, getResp) = try await session.data(for: getRequest)
        let getHTTP = try XCTUnwrap(getResp as? HTTPURLResponse)
        XCTAssertEqual(getHTTP.statusCode, 405)
        XCTAssertEqual(getHTTP.value(forHTTPHeaderField: "Allow"), "POST")

        var postRequest = URLRequest(url: mcpURL(port: port))
        postRequest.httpMethod = "POST"
        let (emptyData, postResp) = try await session.data(for: postRequest)
        let postHTTP = try XCTUnwrap(postResp as? HTTPURLResponse)
        XCTAssertEqual(postHTTP.statusCode, 202)
        XCTAssertEqual(postHTTP.value(forHTTPHeaderField: "X-Accepted"), "yes")
        XCTAssertTrue(emptyData.isEmpty)

        XCTAssertEqual(receivedMethods.withLock { $0 }, ["GET", "POST"])
        await listener.stop()
    }

    func testListenerPassesThroughUnvalidatedHostOriginAndRepeatedProtocolHeaders() async throws {
        struct HeaderSnapshot: Sendable {
            let host: String?
            let origin: String?
            let authorization: String?
            let protocolVersions: [String]
        }

        let snapshot = Mutex<HeaderSnapshot?>(nil)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { request, _ in
            snapshot.withLock {
                $0 = HeaderSnapshot(
                    host: request.value(forHeader: "Host"),
                    origin: request.value(forHeader: "Origin"),
                    authorization: request.value(forHeader: "Authorization"),
                    protocolVersions: request.values(forHeader: "MCP-Protocol-Version")
                )
            }
            return .ok()
        }

        let rawRequest =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: evil.example.com:9999\r\n" +
            "Origin: https://untrusted.example\r\n" +
            "MCP-Protocol-Version: 2026-07-28\r\n" +
            "MCP-Protocol-Version: 2025-11-25\r\n" +
            "Connection: close\r\n" +
            "Content-Length: 0\r\n\r\n"

        let rawResponse = try await sendRawRequestAndReadAll(port: port, rawHTTP: rawRequest)
        XCTAssertTrue(rawResponse.hasPrefix("HTTP/1.1 200 OK\r\n"), "Unexpected response: \(rawResponse)")

        let seen = try XCTUnwrap(snapshot.withLock { $0 })
        XCTAssertEqual(seen.host, "evil.example.com:9999")
        XCTAssertEqual(seen.origin, "https://untrusted.example")
        XCTAssertNil(seen.authorization)
        XCTAssertEqual(seen.protocolVersions, ["2026-07-28", "2025-11-25"])

        await listener.stop()
    }

    // MARK: - SSE Streaming, Immediate Flushing, Backpressure

    func testURLSessionSSEImmediateFlushingAndCleanCompletion() async throws {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            // Seed the initial priming/first SSE event immediately (matching Streamable HTTP
            // servers and URLSession.bytes which may wait for initial headers + first chunk).
            continuation.yield(Data("event: message\ndata: {\"step\":1}\n\n".utf8))
            return MCP.HTTPResponse.stream(
                stream,
                headers: [
                    "Content-Type": "text/event-stream",
                    "Cache-Control": "no-cache, no-transform",
                    "Connection": "keep-alive"
                ]
            )
        }

        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: mcpURL(port: port))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#.utf8)

        let (bytes, response) = try await session.bytes(for: request)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(httpResponse.statusCode, 200)
        XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Type"), "text/event-stream")

        var lineIterator = bytes.lines.makeAsyncIterator()

        // Confirm first event arrives immediately while stream remains open.
        let line1 = try await lineIterator.next()
        let line2 = try await lineIterator.next()
        XCTAssertEqual(line1, "event: message")
        XCTAssertEqual(line2, #"data: {"step":1}"#)

        // Emit second event while stream is STILL open and confirm immediate flush before EOF.
        continuation.yield(Data("event: message\ndata: {\"step\":2}\n\n".utf8))
        let line3 = try await lineIterator.next()
        let line4 = try await lineIterator.next()
        XCTAssertEqual(line3, "event: message")
        XCTAssertEqual(line4, #"data: {"step":2}"#)

        // Emit final event and finish cleanly.
        continuation.yield(Data("event: message\ndata: {\"step\":3}\n\n".utf8))
        continuation.finish()

        let line5 = try await lineIterator.next()
        let line6 = try await lineIterator.next()
        XCTAssertEqual(line5, "event: message")
        XCTAssertEqual(line6, #"data: {"step":3}"#)
        let eof = try await lineIterator.next()
        XCTAssertNil(eof)

        await listener.stop()
    }

    /// Addresses of this process's listening sockets on `port`, read from the kernel.
    private static func listeningAddresses(port: Int) -> [String] {
        (0..<getdtablesize()).compactMap { fd -> String? in
            // macOS does not support reading SO_ACCEPTCONN with getsockopt.
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(getpid(), fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  Int32(info.psi.soi_options) & SO_ACCEPTCONN != 0 else { return nil }
            // The port has the same offset in IPv4 and IPv6 addresses.
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let status = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            guard status == 0, Int(UInt16(bigEndian: address.sin_port)) == port else { return nil }
            guard address.sin_family == sa_family_t(AF_INET) else { return "address family \(address.sin_family)" }
            let host = UInt32(bigEndian: address.sin_addr.s_addr)
            return [24, 16, 8, 0].map { String((host >> $0) & 0xFF) }.joined(separator: ".")
        }
    }

    func testSSEBackpressureThrottlesSlowConsumerAndDeliversAllBytes() async throws {
        let totalChunks = 64
        let chunkSize = 64 * 1024 // 4 MiB total across stream
        let payloadChunk = Data(repeating: UInt8(ascii: "A"), count: chunkSize)
        let chunksPulled = Mutex<Int>(0)

        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            // Use an unfolding pull-based stream so we observe consumer demand directly.
            let emitted = Mutex(0)
            let pullStream = AsyncThrowingStream<Data, any Error> {
                let nextIndex = emitted.withLock { count -> Int? in
                    guard count < totalChunks else { return nil }
                    count += 1
                    return count
                }
                guard let nextIndex else { return nil }
                chunksPulled.withLock { $0 = nextIndex }
                return payloadChunk
            }
            return MCP.HTTPResponse.stream(
                pullStream,
                headers: [
                    "Content-Type": "text/event-stream",
                    "Cache-Control": "no-cache, no-transform"
                ]
            )
        }

        // Open a raw socket with a small receive buffer and pause reading so the kernel
        // send buffer fills and applies write backpressure on the listener.
        let clientTask = Task.detached { () throws -> (Int, Int) in
            let socket = try RawLoopbackSocket(port: port, receiveBufferSize: 8192, timeoutSeconds: 10)
            defer { socket.close() }
            let req =
                "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Connection: close\r\n" +
                "Content-Length: 0\r\n\r\n"
            try socket.sendAll(req)

            // Without calling recv(), wait until pulling has started and then stopped for 200 ms.
            var pulledWhileBlocked = 0
            var unchangedReadings = 0
            let deadline = ContinuousClock.now + .seconds(5)
            while unchangedReadings < 10, ContinuousClock.now < deadline {
                usleep(20000)
                let current = chunksPulled.withLock { $0 }
                unchangedReadings = current > 0 && current == pulledWhileBlocked ? unchangedReadings + 1 : 0
                pulledWhileBlocked = current
            }
            guard unchangedReadings == 10 else { throw POSIXError(.ETIMEDOUT) }

            // Now drain the entire response and verify all bytes arrive intact.
            let fullResponse = try socket.readAllUntilEOF()
            return (pulledWhileBlocked, fullResponse.count)
        }

        let (pulledWhileBlocked, receivedBytes) = try await clientTask.value
        // The kernel held about 10 chunks for a stalled loopback client when measured on macOS 27.
        // Half the stream leaves room for other versions and still catches a writer that waits only occasionally.
        XCTAssertGreaterThan(pulledWhileBlocked, 0)
        XCTAssertLessThan(
            pulledWhileBlocked,
            totalChunks / 2,
            "Expected backpressure to pause pulling long before all \(totalChunks) chunks were emitted."
        )
        XCTAssertEqual(chunksPulled.withLock { $0 }, totalChunks)
        XCTAssertGreaterThanOrEqual(receivedBytes, totalChunks * chunkSize)

        await listener.stop()
    }

    func testStalledResponseWriteTimesOutAndFreesItsConnection() async throws {
        let chunk = Data(repeating: UInt8(ascii: "A"), count: 64 * 1024)
        let producerCancelled = Mutex(false)
        let producer = Mutex<AsyncThrowingStream<Data, any Error>.Continuation?>(nil)
        let listener = MCPHTTPListener(
            configuration: .init(maxConcurrentConnections: 1, writeTimeout: .milliseconds(200))
        )
        let port = try await listener.start(port: 0) { request, _ in
            guard request.value(forHeader: "X-Stall") == "1" else { return .data(Data("served".utf8), statusCode: 200) }
            // 16 MiB is far more than the kernel buffers for a client that never reads.
            // It never finishes by itself, so only the listener can end it.
            let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.onTermination = { reason in
                if case .cancelled = reason { producerCancelled.withLock { $0 = true } }
            }
            for _ in 0..<256 { continuation.yield(chunk) }
            producer.withLock { $0 = continuation }
            return MCP.HTTPResponse.stream(stream, headers: ["Content-Type": "text/event-stream"])
        }

        // End the open stream first so a failed check cannot leave the listener waiting on it.
        func cleanUp() async {
            producer.withLock { $0 }?.finish()
            await listener.stop()
        }

        do {
            let stalled = try RawLoopbackSocket(port: port, receiveBufferSize: 8192)
            defer { stalled.close() }
            try stalled.sendAll(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-Stall: 1\r\nContent-Length: 0\r\n\r\n"
            )
            // Seeing the response start proves this client holds the only connection.
            let status = "HTTP/1.1 200"
            let head = try await Task.detached { try stalled.readPrefix(count: status.utf8.count) }.value
            XCTAssertEqual(String(decoding: head, as: UTF8.self), status)

            // The stalled socket stays open here, so only the write timeout can free its slot.
            var reply = ""
            let deadline = ContinuousClock.now + .seconds(5)
            while !reply.contains("served"), ContinuousClock.now < deadline {
                reply = await (try? sendRawRequestAndReadAll(
                    port: port,
                    rawHTTP: "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
                )) ?? ""
                if !reply.contains("served") { try await Task.sleep(for: .milliseconds(20)) }
            }
            XCTAssertTrue(reply.contains("served"), "A new client must be served after the stalled write times out.")
            let didCancel = await waitUntil { producerCancelled.withLock { $0 } }
            XCTAssertTrue(didCancel, "The write timeout must cancel the response's producer.")
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    func testSSEStreamFailureClosesWithoutCleanChunkTerminator() async throws {
        struct SyntheticStreamError: Error {}

        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { continuation in
                continuation.yield(Data("data: partial\n\n".utf8))
                continuation.finish(throwing: SyntheticStreamError())
            }
            return MCP.HTTPResponse.stream(stream, headers: ["Content-Type": "text/event-stream"])
        }

        let raw =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Content-Length: 0\r\n\r\n"
        let responseText = try await sendRawRequestAndReadAll(port: port, rawHTTP: raw)
        XCTAssertTrue(responseText.contains("HTTP/1.1 200 OK"))
        XCTAssertTrue(responseText.contains("data: partial"))
        XCTAssertFalse(
            responseText.hasSuffix("\r\n0\r\n\r\n"),
            "Aborted SSE stream must not emit a clean chunked EOF terminator."
        )

        await listener.stop()
    }

    // MARK: - Cancellation on Disconnect & Stop

    func testClientDisconnectCancelsInFlightHandlerAndActiveSSEStream() async throws {
        // 1. In-flight handler cancellation on client disconnect.
        let handlerStarted = Mutex(false)
        let handlerCancelled = Mutex(false)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            handlerStarted.withLock { $0 = true }
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(30))
            } onCancel: {
                handlerCancelled.withLock { $0 = true }
            }
            return .ok()
        }

        let rawSocket = try RawLoopbackSocket(port: port)
        try rawSocket.sendAll(
            "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Content-Length: 2\r\n\r\n{}"
        )
        let started = await waitUntil { handlerStarted.withLock { $0 } }
        XCTAssertTrue(started)

        // Disconnect client abruptly while handler is suspended.
        rawSocket.close()

        let cancelled = await waitUntil { handlerCancelled.withLock { $0 } }
        XCTAssertTrue(cancelled, "Expected in-flight handler to be cancelled on client disconnect.")
        await listener.stop()

        // 2. Active SSE stream termination on client disconnect.
        let streamTerminated = Mutex(false)
        let sseListener = MCPHTTPListener()
        let ssePort = try await sseListener.start(port: 0) { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { continuation in
                continuation.onTermination = { _ in
                    streamTerminated.withLock { $0 = true }
                }
                continuation.yield(Data("data: priming\n\n".utf8))
            }
            return MCP.HTTPResponse.stream(stream, headers: ["Content-Type": "text/event-stream"])
        }

        let sseSocket = try RawLoopbackSocket(port: ssePort)
        try sseSocket.sendAll(
            "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(ssePort)\r\n" +
                "Content-Length: 0\r\n\r\n"
        )
        let priming = try await Task.detached {
            try sseSocket.readUntilMarker(Data("priming".utf8))
        }.value
        XCTAssertTrue(String(decoding: priming, as: UTF8.self).contains("priming"))

        sseSocket.close()

        let terminated = await waitUntil { streamTerminated.withLock { $0 } }
        XCTAssertTrue(terminated, "Expected active SSE stream to terminate on client disconnect.")
        await sseListener.stop()
    }

    func testStopCancelsActiveClientsAndStreamsAndSupportsRestartOnSamePort() async throws {
        let handlerStarted = Mutex(false)
        let handlerCancelled = Mutex(false)
        let sseTerminated = Mutex(false)

        let listener = MCPHTTPListener()
        let boundPort = try await listener.start(port: 0) { request, _ in
            if request.value(forHeader: "X-Mode") == "sse" {
                let stream = AsyncThrowingStream<Data, any Error> { continuation in
                    continuation.onTermination = { _ in
                        sseTerminated.withLock { $0 = true }
                    }
                    continuation.yield(Data("data: alive\n\n".utf8))
                }
                return MCP.HTTPResponse.stream(stream, headers: ["Content-Type": "text/event-stream"])
            }
            handlerStarted.withLock { $0 = true }
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .seconds(30))
            } onCancel: {
                handlerCancelled.withLock { $0 = true }
            }
            return .ok()
        }

        // Open one slow handler client and one active SSE client.
        let slowSocket = try RawLoopbackSocket(port: boundPort)
        defer { slowSocket.close() }
        try slowSocket.sendAll(
            "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(boundPort)\r\n" +
                "Content-Length: 2\r\n\r\n{}"
        )

        let sseSocket = try RawLoopbackSocket(port: boundPort)
        defer { sseSocket.close() }
        try sseSocket.sendAll(
            "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(boundPort)\r\n" +
                "X-Mode: sse\r\n" +
                "Content-Length: 0\r\n\r\n"
        )

        let bothActive = await waitUntil { handlerStarted.withLock { $0 } }
        XCTAssertTrue(bothActive)
        let sseChunk = try await Task.detached {
            try sseSocket.readUntilMarker(Data("alive".utf8))
        }.value
        XCTAssertTrue(String(decoding: sseChunk, as: UTF8.self).contains("alive"))

        // Concurrent stop() calls must both cleanly wait for teardown without racing.
        async let stopOne: Void = listener.stop()
        async let stopTwo: Void = listener.stop()
        _ = await (stopOne, stopTwo)

        XCTAssertTrue(handlerCancelled.withLock { $0 }, "stop() must cancel active handlers.")
        XCTAssertTrue(sseTerminated.withLock { $0 }, "stop() must terminate active SSE streams.")

        // Idempotent stop on already-stopped listener.
        await listener.stop()

        // Restart immediately on the exact same port.
        let restartedPort = try await listener.start(port: boundPort) { _, port in
            .data(Data("restarted:\(port)".utf8), statusCode: 200, headers: ["Content-Type": "text/plain"])
        }
        XCTAssertEqual(restartedPort, boundPort)

        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: mcpURL(port: restartedPort))
        req.httpMethod = "POST"
        let (data, response) = try await session.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "restarted:\(boundPort)")

        await listener.stop()
    }

    func testRestartWhileStopIsWaitingForAConnectionToDrain() async throws {
        let listener = MCPHTTPListener()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let release = Task { for await _ in gate.stream { break } }
        let entered = Mutex(false)
        let cancelled = Mutex(false)
        let port = try await listener.start(port: 0) { _, _ in
            await withTaskCancellationHandler {
                entered.withLock { $0 = true }
                await release.value
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
            return .ok()
        }

        let socket = try RawLoopbackSocket(port: port)
        defer { socket.close() }
        try socket.sendAll(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 0\r\n\r\n"
        )
        let wasServing = await waitUntil { entered.withLock { $0 } }
        XCTAssertTrue(wasServing)
        let stopping = Task(priority: .low) { await listener.stop() }
        let wasDraining = await waitUntil { cancelled.withLock { $0 } }
        XCTAssertTrue(wasDraining)
        let restarting = Task(priority: .high) {
            try await listener.start(port: port) { _, _ in .ok() }
        }
        // Let the restart reach the shared stop task before teardown completes.
        try await Task.sleep(for: .milliseconds(15))
        gate.continuation.finish()
        let restarted = try await restarting.value
        await stopping.value
        XCTAssertEqual(restarted, port)
        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(from: mcpURL(port: port))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        await listener.stop()
    }

    // MARK: - Port In Use, Invalid Port, Already Running, Loopback Only

    func testPortInUseAndLifecycleErrors() async throws {
        let first = MCPHTTPListener()
        let second = MCPHTTPListener()

        do {
            _ = try await first.start(port: -1) { _, _ in .ok() }
            XCTFail("Expected invalidPort error for -1")
        } catch let error as MCPHTTPListenerError {
            XCTAssertEqual(error, .invalidPort(-1))
        }

        do {
            _ = try await first.start(port: 70_000) { _, _ in .ok() }
            XCTFail("Expected invalidPort error for 70000")
        } catch let error as MCPHTTPListenerError {
            XCTAssertEqual(error, .invalidPort(70_000))
        }

        let boundPort = try await first.start(port: 0) { _, _ in .ok() }

        do {
            _ = try await first.start(port: 0) { _, _ in .ok() }
            XCTFail("Expected alreadyRunning error")
        } catch let error as MCPHTTPListenerError {
            XCTAssertEqual(error, .alreadyRunning(port: boundPort))
        }

        do {
            _ = try await second.start(port: boundPort) { _, _ in .ok() }
            XCTFail("Expected portInUse error")
        } catch let error as MCPHTTPListenerError {
            XCTAssertEqual(error, .portInUse(port: boundPort))
        }

        // Connecting to 127.0.0.1 also works with a wildcard bind, so check the bound address itself.
        XCTAssertEqual(Self.listeningAddresses(port: boundPort), ["127.0.0.1"])

        // Verify IPv6 loopback (::1) is NOT bound (127.0.0.1 ONLY).
        let ipv6Connected = try await Task.detached { () throws -> Bool in
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(boundPort).bigEndian
            addr.sin6_addr = in6addr_loopback
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            return rc == 0
        }.value
        XCTAssertFalse(ipv6Connected, "Listener must bind strictly to 127.0.0.1, not ::1.")

        await first.stop()
        await second.stop()
    }

    // MARK: - Bounded Request Body (4 MiB per MCPInputLimits.default.maxMessageBytes)

    func testBoundedRequestBodyExact4MiBAllowedAndOver4MiBRejected() async throws {
        let handlerCalls = Mutex(0)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { request, _ in
            handlerCalls.withLock { $0 += 1 }
            let count = request.body?.count ?? 0
            return .data(Data("\(count)".utf8), statusCode: 200)
        }

        let session = makeEphemeralSession()
        defer { session.invalidateAndCancel() }

        let limit = MCPInputLimits.default.maxMessageBytes
        XCTAssertEqual(limit, 4 * 1024 * 1024)

        // Exactly 4 MiB must succeed.
        var exactRequest = URLRequest(url: mcpURL(port: port))
        exactRequest.httpMethod = "POST"
        exactRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        exactRequest.httpBody = Data(repeating: UInt8(ascii: "x"), count: limit)
        let (exactData, exactResp) = try await session.data(for: exactRequest)
        let exactHTTP = try XCTUnwrap(exactResp as? HTTPURLResponse)
        XCTAssertEqual(exactHTTP.statusCode, 200)
        XCTAssertEqual(String(decoding: exactData, as: UTF8.self), "\(limit)")
        XCTAssertEqual(handlerCalls.withLock { $0 }, 1)

        // 4 MiB + 1 byte must be rejected with 413 without calling handler.
        var overRequest = URLRequest(url: mcpURL(port: port))
        overRequest.httpMethod = "POST"
        overRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        overRequest.httpBody = Data(repeating: UInt8(ascii: "x"), count: limit + 1)
        let (_, overResp) = try await session.data(for: overRequest)
        let overHTTP = try XCTUnwrap(overResp as? HTTPURLResponse)
        XCTAssertEqual(overHTTP.statusCode, 413)
        XCTAssertEqual(handlerCalls.withLock { $0 }, 1)

        // Chunked request body over limit must also return 413.
        let smallLimitListener = MCPHTTPListener(configuration: .init(maxBodyBytes: 1024))
        let smallPort = try await smallLimitListener.start(port: 0) { _, _ in
            XCTFail("Handler must not be called for oversized chunked body.")
            return .ok()
        }
        let oversizedChunk = String(repeating: "a", count: 1025)
        let chunkedRaw =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(smallPort)\r\n" +
            "Transfer-Encoding: chunked\r\n\r\n" +
            "\(String(oversizedChunk.utf8.count, radix: 16))\r\n" +
            "\(oversizedChunk)\r\n" +
            "0\r\n\r\n"
        let chunkedResponse = try await sendRawRequestAndReadAll(port: smallPort, rawHTTP: chunkedRaw)
        XCTAssertTrue(chunkedResponse.hasPrefix("HTTP/1.1 413"), "Expected 413, got: \(chunkedResponse)")
        XCTAssertTrue(chunkedResponse.lowercased().contains("connection: close"))

        await smallLimitListener.stop()
        await listener.stop()
    }

    // MARK: - Unsupported Paths & Duplicate Sensitive Headers

    func testUnsupportedPathsRejectedWithoutCallingHandler() async throws {
        let handlerCalls = Mutex(0)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            handlerCalls.withLock { $0 += 1 }
            return .ok()
        }

        let unsupportedURIs = [
            "/",
            "/other",
            "/mcp/",
            "/mcp/server-card",
            "/mcp?",
            "/mcp?token=synthetic",
            "/mcp?ignored=1",
            "//mcp",
            "/mcp/../mcp",
            "/%6dcp"
        ]

        for uri in unsupportedURIs {
            let raw =
                "POST \(uri) HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Connection: close\r\n" +
                "Content-Length: 0\r\n\r\n"
            let response = try await sendRawRequestAndReadAll(port: port, rawHTTP: raw)
            XCTAssertTrue(
                response.hasPrefix("HTTP/1.1 404"),
                "Expected 404 for \(uri), got: \(response)"
            )
        }

        XCTAssertEqual(handlerCalls.withLock { $0 }, 0)

        // Exact /mcp path with no query string succeeds.
        let validRaw =
            "POST /mcp HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Connection: close\r\n" +
            "Content-Length: 0\r\n\r\n"
        let validResponse = try await sendRawRequestAndReadAll(port: port, rawHTTP: validRaw)
        XCTAssertTrue(validResponse.hasPrefix("HTTP/1.1 200"))
        XCTAssertEqual(handlerCalls.withLock { $0 }, 1)

        await listener.stop()
    }

    func testDuplicateSensitiveHeadersRejectedWith400() async throws {
        let handlerCalls = Mutex(0)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { _, _ in
            handlerCalls.withLock { $0 += 1 }
            return .ok()
        }

        let cases: [(name: String, extraHeaders: String)] = [
            ("Host", "Host: 127.0.0.1:\(port)\r\nHost: 127.0.0.1:\(port)\r\n"),
            ("Origin", "Host: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\norigin: http://evil.example\r\n"),
            ("Authorization", "Host: 127.0.0.1:\(port)\r\nAuthorization: Bearer a\r\nAUTHORIZATION: Bearer b\r\n"),
            ("Content-Type", "Host: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Type: text/plain\r\n"),
            ("Content-Length", "Host: 127.0.0.1:\(port)\r\nContent-Length: 0\r\nContent-Length: 0\r\n")
        ]

        for testCase in cases {
            let hasExplicitCL = testCase.name == "Content-Length"
            let raw =
                "POST /mcp HTTP/1.1\r\n" +
                testCase.extraHeaders +
                (hasExplicitCL ? "" : "Content-Length: 0\r\n") +
                "\r\n"
            let response = try await sendRawRequestAndReadAll(port: port, rawHTTP: raw)
            XCTAssertTrue(
                response.hasPrefix("HTTP/1.1 400"),
                "Expected 400 for duplicate \(testCase.name), got: \(response)"
            )
            XCTAssertTrue(
                response.lowercased().contains("connection: close"),
                "Expected Connection: close for duplicate \(testCase.name)"
            )
        }

        XCTAssertEqual(handlerCalls.withLock { $0 }, 0)
        await listener.stop()
    }

    func testAmbiguousSensitiveHeadersIncludeConflictingFraming() {
        for names in [["Content-Length", "transfer-encoding"], ["TRANSFER-ENCODING", "Host", "content-length"], ["Host", "HOST"]] {
            XCTAssertTrue(MCPHTTPListener.hasAmbiguousSensitiveHeaders(names), "\(names)")
        }
        for names in [["Host", "Content-Length"], ["Host", "Transfer-Encoding"], ["Accept", "accept"]] {
            XCTAssertFalse(MCPHTTPListener.hasAmbiguousSensitiveHeaders(names), "\(names)")
        }
    }

    // MARK: - Keep-Alive vs Connection: Close

    func testHTTP11KeepAliveReuseAndConnectionCloseHandling() async throws {
        let counter = Mutex(0)
        let listener = MCPHTTPListener()
        let port = try await listener.start(port: 0) { request, _ in
            let n = counter.withLock { val -> Int in
                val += 1
                return val
            }
            if request.value(forHeader: "X-SSE") == "1" {
                let stream = AsyncThrowingStream<Data, any Error> { continuation in
                    continuation.yield(Data("data: ping\n\n".utf8))
                    continuation.finish()
                }
                return MCP.HTTPResponse.stream(
                    stream,
                    headers: [
                        "Content-Type": "text/event-stream",
                        "Connection": "keep-alive"
                    ]
                )
            }
            return .data(Data("reply-\(n)".utf8), statusCode: 200)
        }

        // Reuse one TCP connection for two sequential HTTP/1.1 requests, then close on the third.
        let responses = try await Task.detached { () throws -> [String] in
            let socket = try RawLoopbackSocket(port: port)
            defer { socket.close() }

            let req1 =
                "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Content-Length: 0\r\n\r\n"
            try socket.sendAll(req1)
            let resp1 = String(decoding: try socket.readUntilMarker(Data("reply-1".utf8)), as: UTF8.self)

            let req2 =
                "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Content-Length: 0\r\n\r\n"
            try socket.sendAll(req2)
            let resp2 = String(decoding: try socket.readUntilMarker(Data("reply-2".utf8)), as: UTF8.self)

            // Client asks for Connection: close on an SSE response whose handler set keep-alive;
            // listener must honor client's Connection: close and close after EOF.
            let req3 =
                "POST /mcp HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "X-SSE: 1\r\n" +
                "Connection: close\r\n" +
                "Content-Length: 0\r\n\r\n"
            try socket.sendAll(req3)
            let resp3 = String(decoding: try socket.readAllUntilEOF(), as: UTF8.self)

            return [resp1, resp2, resp3]
        }.value

        XCTAssertTrue(responses[0].contains("reply-1"))
        XCTAssertTrue(responses[1].contains("reply-2"))
        XCTAssertTrue(responses[2].contains("data: ping"))
        let closingHead = try XCTUnwrap(responses[2].components(separatedBy: "\r\n\r\n").first)
        let connectionValues = closingHead.components(separatedBy: "\r\n").compactMap { line -> String? in
            let field = line.split(separator: ":", maxSplits: 1)
            guard field.count == 2, field[0].lowercased() == "connection" else { return nil }
            return field[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        XCTAssertEqual(connectionValues, ["close"], "The handler's keep-alive value must be replaced, not joined.")
        XCTAssertTrue(responses[2].hasSuffix("\r\n0\r\n\r\n"))

        await listener.stop()
    }

    // MARK: - Timeouts & Connection Limits

    func testHeadBodyAndIdleTimeouts() async throws {
        let listener = MCPHTTPListener(
            configuration: .init(
                requestHeadTimeout: .milliseconds(250),
                requestBodyTimeout: .milliseconds(250),
                keepAliveIdleTimeout: .milliseconds(250)
            )
        )
        let port = try await listener.start(port: 0) { _, _ in
            .data(Data("ok".utf8), statusCode: 200)
        }

        do {
            // 1. Slowloris head timeout: incomplete headers -> server closes connection.
            async let headTimedOut: Bool = Self.withBlockingSocket(port: port, timeoutSeconds: 3) { socket in
                try socket.sendAll("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n")
                let data = try socket.readAllUntilEOF()
                return data.isEmpty
            }

            // 2. Stalled body timeout: headers complete, body never finishes -> 408 Request Timeout.
            async let bodyTimeoutResp: String = Self.withBlockingSocket(port: port, timeoutSeconds: 3) { socket in
                try socket.sendAll(
                    "POST /mcp HTTP/1.1\r\n" +
                        "Host: 127.0.0.1:\(port)\r\n" +
                        "Content-Length: 100\r\n\r\n" +
                        "partial"
                )
                let data = try socket.readAllUntilEOF()
                return String(decoding: data, as: UTF8.self)
            }

            // 3. Keep-alive idle timeout: complete one request, remain idle -> server closes cleanly.
            async let idleClosed: Bool = Self.withBlockingSocket(port: port, timeoutSeconds: 3) { socket in
                try socket.sendAll(
                    "POST /mcp HTTP/1.1\r\n" +
                        "Host: 127.0.0.1:\(port)\r\n" +
                        "Content-Length: 0\r\n\r\n"
                )
                let initialResponse = try socket.readUntilMarker(Data("ok".utf8))
                let remainder = try socket.readAllUntilEOF()
                return initialResponse.range(of: Data("ok".utf8)) != nil && remainder.isEmpty
            }

            let (headResult, bodyResult, idleResult) = try await (headTimedOut, bodyTimeoutResp, idleClosed)

            XCTAssertTrue(headResult, "Incomplete request head should close after head timeout.")
            XCTAssertTrue(bodyResult.hasPrefix("HTTP/1.1 408"), "Expected 408, got: \(bodyResult)")
            XCTAssertTrue(bodyResult.lowercased().contains("connection: close"))
            XCTAssertTrue(idleResult, "Idle keep-alive connection should close cleanly after idle timeout.")
        } catch {
            await listener.stop()
            throw error
        }

        await listener.stop()
    }

    func testIdleAndHeadTimeoutsApplyToTheirOwnPhase() async throws {
        func startListener(head: Duration, idle: Duration) async throws -> (MCPHTTPListener, Int) {
            let listener = MCPHTTPListener(configuration: .init(requestHeadTimeout: head, keepAliveIdleTimeout: idle))
            let port = try await listener.start(port: 0) { _, _ in .data(Data("ok".utf8), statusCode: 200) }
            return (listener, port)
        }

        let (patientIdle, patientPort) = try await startListener(head: .milliseconds(500), idle: .seconds(10))
        let (patientHead, impatientPort) = try await startListener(head: .seconds(10), idle: .milliseconds(250))
        do {
            // An idle connection outlives the shorter head timeout and still serves a second request.
            async let reused: Bool = Self.withBlockingSocket(port: patientPort, timeoutSeconds: 3) { socket in
                let request = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(patientPort)\r\nContent-Length: 0\r\n\r\n"
                let marker = Data("\r\n\r\nok".utf8)
                try socket.sendAll(request)
                guard try socket.readUntilMarker(marker).range(of: marker) != nil else { return false }
                usleep(1_000_000)
                try socket.sendAll(request)
                return try socket.readUntilMarker(marker).range(of: marker) != nil
            }
            // With the settings reversed, the server closes the idle connection within the 3 second read limit.
            async let closed: Bool = Self.withBlockingSocket(port: impatientPort, timeoutSeconds: 3) { socket in
                try socket.sendAll("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(impatientPort)\r\nContent-Length: 0\r\n\r\n")
                return try socket.readAllUntilEOF().range(of: Data("\r\n\r\nok".utf8)) != nil
            }
            let (wasReused, wasClosed) = try await (reused, closed)
            XCTAssertTrue(wasReused, "The head timeout must not close an idle connection.")
            XCTAssertTrue(wasClosed, "The idle timeout must close a connection after its first request.")
        } catch {
            await patientIdle.stop()
            await patientHead.stop()
            throw error
        }
        await patientIdle.stop()
        await patientHead.stop()
    }

    func testMaxConcurrentConnectionsEnforcedAndRecovers() async throws {
        let activeStreams = Mutex(0)
        let listener = MCPHTTPListener(
            configuration: .init(
                maxConcurrentConnections: 2,
                requestHeadTimeout: .seconds(5),
                requestBodyTimeout: .seconds(5),
                keepAliveIdleTimeout: .seconds(5)
            )
        )
        let port = try await listener.start(port: 0) { request, _ in
            if request.value(forHeader: "X-Hold") == "1" {
                let stream = AsyncThrowingStream<Data, any Error> { continuation in
                    activeStreams.withLock { $0 += 1 }
                    continuation.onTermination = { _ in
                        activeStreams.withLock { $0 -= 1 }
                    }
                    continuation.yield(Data("data: held\n\n".utf8))
                }
                return MCP.HTTPResponse.stream(stream, headers: ["Content-Type": "text/event-stream"])
            }
            return .data(Data("admitted".utf8), statusCode: 200)
        }

        // Open 2 persistent SSE connections to saturate maxConcurrentConnections == 2.
        let holder1 = try RawLoopbackSocket(port: port)
        let holder2 = try RawLoopbackSocket(port: port)
        defer {
            holder1.close()
            holder2.close()
        }

        for holder in [holder1, holder2] {
            try holder.sendAll(
                "POST /mcp HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:\(port)\r\n" +
                    "X-Hold: 1\r\n" +
                    "Content-Length: 0\r\n\r\n"
            )
        }
        _ = try await Task.detached {
            _ = try holder1.readUntilMarker(Data("held".utf8))
            _ = try holder2.readUntilMarker(Data("held".utf8))
        }.value

        let twoActive = await waitUntil { activeStreams.withLock { $0 == 2 } }
        XCTAssertTrue(twoActive)

        // A 3rd connection must be closed immediately by the listener without being admitted.
        let thirdRejected = try await Task.detached { () -> Bool in
            do {
                let third = try RawLoopbackSocket(port: port, timeoutSeconds: 2)
                defer { third.close() }
                try third.sendAll(
                    "POST /mcp HTTP/1.1\r\n" +
                        "Host: 127.0.0.1:\(port)\r\n" +
                        "Connection: close\r\n" +
                        "Content-Length: 0\r\n\r\n"
                )
                let response = try third.readAllUntilEOF()
                return response.isEmpty
            } catch let error as POSIXError where [.EPIPE, .ECONNRESET, .ENOTCONN].contains(error.code) {
                return true
            }
        }.value
        XCTAssertTrue(thirdRejected, "Connection above maxConcurrentConnections must be rejected.")

        // Release one slot and verify a new request succeeds immediately.
        holder1.close()
        let droppedToOne = await waitUntil { activeStreams.withLock { $0 == 1 } }
        XCTAssertTrue(droppedToOne)

        let recoveredResponse = try await sendRawRequestAndReadAll(
            port: port,
            rawHTTP: "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        )
        XCTAssertTrue(recoveredResponse.contains("admitted"))

        await listener.stop()
    }
}
