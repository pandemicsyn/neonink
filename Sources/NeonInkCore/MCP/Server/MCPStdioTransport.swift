import Darwin
import Foundation
import Synchronization

public enum MCPTransportError: Error, Equatable, Sendable {
    case isolationFailed(errnoCode: Int32)
    case readFailed(errnoCode: Int32)
    case writeFailed(errnoCode: Int32)
    case embeddedNewlineInFrame
    case brokenPipe
}

/// Captures isolated file descriptors for stdio JSON-RPC framing so stray writes to
/// `STDOUT_FILENO` (such as `print()` or library C `printf`) are routed to stderr and
/// cannot corrupt the MCP protocol stream.
public struct MCPStdioChannels: Sendable {
    public let inputFD: Int32
    public let protocolOutputFD: Int32
    public let diagnosticFD: Int32
    public let ownsProtocolOutputFD: Bool

    public init(
        inputFD: Int32,
        protocolOutputFD: Int32,
        diagnosticFD: Int32,
        ownsProtocolOutputFD: Bool = false
    ) {
        self.inputFD = inputFD
        self.protocolOutputFD = protocolOutputFD
        self.diagnosticFD = diagnosticFD
        self.ownsProtocolOutputFD = ownsProtocolOutputFD
    }

    public func closeOwnedDescriptors() {
        if ownsProtocolOutputFD && protocolOutputFD >= 0 {
            _ = Darwin.close(protocolOutputFD)
        }
    }
}

public enum MCPStdioIsolation {
    /// Duplicates `STDOUT_FILENO` onto a private descriptor reserved exclusively for
    /// MCP JSON-RPC responses, redirects `STDOUT_FILENO` to `STDERR_FILENO`, and ignores `SIGPIPE`.
    public static func isolateProcessStdio() throws -> MCPStdioChannels {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        return try isolate(
            inputFD: STDIN_FILENO,
            stdoutFD: STDOUT_FILENO,
            stderrFD: STDERR_FILENO
        )
    }

    /// Testable descriptor-level stdout isolation: duplicates `stdoutFD` onto a private
    /// protocol output descriptor with `FD_CLOEXEC`, then redirects `stdoutFD` to `stderrFD`.
    public static func isolate(
        inputFD: Int32,
        stdoutFD: Int32,
        stderrFD: Int32
    ) throws -> MCPStdioChannels {
        if stdoutFD == STDOUT_FILENO {
            _ = Darwin.fflush(Darwin.stdout)
        }
        let duplicated = Darwin.dup(stdoutFD)
        guard duplicated >= 0 else {
            throw MCPTransportError.isolationFailed(errnoCode: errno)
        }
        _ = Darwin.fcntl(duplicated, F_SETFD, FD_CLOEXEC)

        if Darwin.dup2(stderrFD, stdoutFD) < 0 {
            let err = errno
            _ = Darwin.close(duplicated)
            throw MCPTransportError.isolationFailed(errnoCode: err)
        }

        return MCPStdioChannels(
            inputFD: inputFD,
            protocolOutputFD: duplicated,
            diagnosticFD: stderrFD,
            ownsProtocolOutputFD: true
        )
    }
}

/// Thread-safe diagnostic logger writing only to the configured stderr/diagnostic descriptor.
public final class MCPDiagnosticLogger: Sendable {
    private let fd: Int32
    private let lock = Mutex<Void>(())

    public init(fileDescriptor: Int32 = STDERR_FILENO) {
        self.fd = fileDescriptor
    }

    public func log(_ message: String) {
        let sanitized = message.replacingOccurrences(of: "\n", with: " ")
        let line = Data("[neonink-mcp] \(sanitized)\n".utf8)
        lock.withLock { _ in
            _ = try? MCPFramedLineWriter.writeAll(line, to: fd)
        }
    }
}

public enum MCPReadLineEvent: Equatable, Sendable {
    case line(Data)
    case oversized(limitBytes: Int)
    case eof
}

/// Incrementally reads newline-delimited frames from a POSIX file descriptor with a hard
/// byte cap per message. Lines exceeding `maxLineBytes` are discarded in constant memory
/// until the next newline or EOF so malformed streams cannot exhaust memory.
public struct MCPBoundedLineReader: Sendable {
    private let fd: Int32
    private let maxLineBytes: Int
    private let chunkSize: Int

    private var readBuffer: [UInt8]
    private var pendingBytes: [UInt8] = []
    private var pendingStart: Int = 0
    private var currentLine: [UInt8] = []
    private var discardingOverflow: Bool = false
    private var reachedEOF: Bool = false

    public init(
        fileDescriptor: Int32,
        maxLineBytes: Int,
        chunkSize: Int = 16 * 1024
    ) {
        self.fd = fileDescriptor
        self.maxLineBytes = max(1024, maxLineBytes)
        self.chunkSize = max(512, chunkSize)
        self.readBuffer = [UInt8](repeating: 0, count: max(512, chunkSize))
    }

    public mutating func nextLine() throws -> MCPReadLineEvent {
        while true {
            if let event = drainPending() {
                return event
            }

            if reachedEOF {
                if discardingOverflow {
                    discardingOverflow = false
                    currentLine.removeAll(keepingCapacity: false)
                    return .oversized(limitBytes: maxLineBytes)
                }
                if !currentLine.isEmpty {
                    let result = stripTrailingCarriageReturn(currentLine)
                    currentLine.removeAll(keepingCapacity: false)
                    return .line(Data(result))
                }
                return .eof
            }

            let bytesRead = try readChunk()
            if bytesRead == 0 {
                reachedEOF = true
            } else {
                pendingBytes.replaceSubrange(
                    pendingBytes.startIndex..<pendingBytes.endIndex,
                    with: readBuffer.prefix(bytesRead)
                )
                pendingStart = 0
            }
        }
    }

    private mutating func drainPending() -> MCPReadLineEvent? {
        while pendingStart < pendingBytes.count {
            let slice = pendingBytes[pendingStart..<pendingBytes.count]
            if let newlineIndex = slice.firstIndex(of: 0x0A) { // '\n'
                let segment = pendingBytes[pendingStart..<newlineIndex]
                pendingStart = newlineIndex + 1

                if discardingOverflow {
                    discardingOverflow = false
                    currentLine.removeAll(keepingCapacity: false)
                    return .oversized(limitBytes: maxLineBytes)
                }

                if currentLine.count + segment.count > maxLineBytes {
                    currentLine.removeAll(keepingCapacity: false)
                    return .oversized(limitBytes: maxLineBytes)
                }

                currentLine.append(contentsOf: segment)
                let result = stripTrailingCarriageReturn(currentLine)
                currentLine.removeAll(keepingCapacity: true)
                return .line(Data(result))
            } else {
                let remaining = pendingBytes[pendingStart..<pendingBytes.count]
                pendingStart = pendingBytes.count

                if discardingOverflow {
                    continue
                }

                if currentLine.count + remaining.count > maxLineBytes {
                    currentLine.removeAll(keepingCapacity: false)
                    discardingOverflow = true
                    continue
                }

                currentLine.append(contentsOf: remaining)
            }
        }

        if pendingStart > 0 && pendingStart >= pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true)
            pendingStart = 0
        }
        return nil
    }

    private mutating func readChunk() throws -> Int {
        let descriptor = fd
        let outcome = readBuffer.withUnsafeMutableBytes { rawBuffer -> (bytesRead: Int, err: Int32) in
            guard let baseAddress = rawBuffer.baseAddress else { return (0, 0) }
            while true {
                let result = Darwin.read(descriptor, baseAddress, rawBuffer.count)
                if result < 0 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    return (-1, err)
                }
                return (result, 0)
            }
        }
        if outcome.bytesRead < 0 {
            throw MCPTransportError.readFailed(errnoCode: outcome.err)
        }
        return outcome.bytesRead
    }

    private func stripTrailingCarriageReturn(_ bytes: [UInt8]) -> [UInt8] {
        if bytes.last == 0x0D {
            return Array(bytes.dropLast())
        }
        return bytes
    }
}

/// Writes single-line newline-delimited JSON-RPC frames to a dedicated protocol output descriptor.
public struct MCPFramedLineWriter: Sendable {
    private let fd: Int32

    public init(fileDescriptor: Int32) {
        self.fd = fileDescriptor
    }

    public func writeFrame(_ payload: Data) throws {
        if payload.contains(0x0A) || payload.contains(0x0D) {
            throw MCPTransportError.embeddedNewlineInFrame
        }
        var framed = Data()
        framed.reserveCapacity(payload.count + 1)
        framed.append(payload)
        framed.append(0x0A)
        try Self.writeAll(framed, to: fd)
    }

    public static func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    if err == EPIPE {
                        throw MCPTransportError.brokenPipe
                    }
                    throw MCPTransportError.writeFailed(errnoCode: err)
                }
                offset += written
            }
        }
    }
}

/// Runs an `MCPServer` over isolated stdio file descriptors until EOF or client disconnect.
public struct MCPStdioServerRunner: Sendable {
    private let server: MCPServer
    private let channels: MCPStdioChannels
    private let maxMessageBytes: Int
    private let logger: MCPDiagnosticLogger?

    public init(
        server: MCPServer,
        channels: MCPStdioChannels,
        maxMessageBytes: Int = MCPInputLimits.default.maxMessageBytes,
        logger: MCPDiagnosticLogger? = nil
    ) {
        self.server = server
        self.channels = channels
        self.maxMessageBytes = max(1024, maxMessageBytes)
        self.logger = logger
    }

    public func run() async throws {
        var reader = MCPBoundedLineReader(
            fileDescriptor: channels.inputFD,
            maxLineBytes: maxMessageBytes
        )
        let writer = MCPFramedLineWriter(fileDescriptor: channels.protocolOutputFD)

        while !Task.isCancelled {
            let event = try reader.nextLine()
            switch event {
            case .eof:
                return

            case .oversized(let limitBytes):
                let errorResponse = MCPJSONRPCResponse.failure(
                    id: nil,
                    code: .invalidRequest,
                    message: "Message exceeds maximum allowed size of \(limitBytes) bytes."
                )
                let frame = (try? MCPJSONCodec.encodeCompact(errorResponse))
                    ?? Data("{\"error\":{\"code\":-32600,\"message\":\"Message exceeds maximum allowed size.\"},\"id\":null,\"jsonrpc\":\"2.0\"}".utf8)
                do {
                    try writer.writeFrame(frame)
                } catch MCPTransportError.brokenPipe {
                    logger?.log("Client closed stdout pipe.")
                    return
                }

            case .line(let lineData):
                if let responseData = await server.handleMessageLine(lineData) {
                    do {
                        try writer.writeFrame(responseData)
                    } catch MCPTransportError.brokenPipe {
                        logger?.log("Client closed stdout pipe.")
                        return
                    }
                }
            }
        }
    }
}

// MARK: - CLI Options

public enum MCPServerCLIAction: Equatable, Sendable {
    case run(stateURL: URL?)
    case printHelp
    case printVersion
}

public struct MCPServerCLIError: Error, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public enum MCPServerCLIOptions {
    public static func parse(_ arguments: [String]) throws -> MCPServerCLIAction {
        var stateURL: URL?
        var index = 1 // Skip argv[0]

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                return .printHelp
            case "--version", "-v":
                return .printVersion
            case "--state-url":
                let valueIndex = index + 1
                guard valueIndex < arguments.count else {
                    throw MCPServerCLIError("Missing value for --state-url.")
                }
                let rawPath = arguments[valueIndex]
                guard !rawPath.isEmpty else {
                    throw MCPServerCLIError("--state-url path must not be empty.")
                }
                stateURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL
                index += 2
            default:
                if arg.hasPrefix("--state-url=") {
                    let rawPath = String(arg.dropFirst("--state-url=".count))
                    guard !rawPath.isEmpty else {
                        throw MCPServerCLIError("--state-url path must not be empty.")
                    }
                    stateURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL
                    index += 1
                } else {
                    throw MCPServerCLIError("Unknown option: '\(arg)'. Use --help for usage.")
                }
            }
        }

        return .run(stateURL: stateURL)
    }

    public static var helpText: String {
        """
        neonink-mcp \(MCPServerInfo.defaultVersion) — Neon Ink standalone MCP stdio server

        Usage:
          neonink-mcp [--state-url <path>]
          neonink-mcp --version
          neonink-mcp --help

        Options:
          --state-url <path>  Override the Neon Ink app state.json path used to derive
                              MCP storage outside user libraries.
          -v, --version       Print version information and exit.
          -h, --help          Print this help message and exit.
        """
    }
}
