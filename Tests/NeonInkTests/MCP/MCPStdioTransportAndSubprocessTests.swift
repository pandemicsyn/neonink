import Darwin
import Foundation
import NeonInkCore
import XCTest

final class MCPStdioTransportAndSubprocessTests: XCTestCase {
    // MARK: - CLI Options

    func testCLIOptionParsing() throws {
        XCTAssertEqual(try MCPServerCLIOptions.parse(["neonink-mcp"]), .run(stateURL: nil))
        XCTAssertEqual(try MCPServerCLIOptions.parse(["neonink-mcp", "--help"]), .printHelp)
        XCTAssertEqual(try MCPServerCLIOptions.parse(["neonink-mcp", "-h"]), .printHelp)
        XCTAssertEqual(try MCPServerCLIOptions.parse(["neonink-mcp", "--version"]), .printVersion)
        XCTAssertEqual(try MCPServerCLIOptions.parse(["neonink-mcp", "-v"]), .printVersion)

        let expected = URL(fileURLWithPath: "/tmp/neonink-test/state.json").standardizedFileURL
        XCTAssertEqual(
            try MCPServerCLIOptions.parse(["neonink-mcp", "--state-url", "/tmp/neonink-test/state.json"]),
            .run(stateURL: expected)
        )
        XCTAssertEqual(
            try MCPServerCLIOptions.parse(["neonink-mcp", "--state-url=/tmp/neonink-test/state.json"]),
            .run(stateURL: expected)
        )

        XCTAssertThrowsError(try MCPServerCLIOptions.parse(["neonink-mcp", "--state-url"]))
        XCTAssertThrowsError(try MCPServerCLIOptions.parse(["neonink-mcp", "--unknown"]))
    }

    // MARK: - Stdout Isolation & Bounded Line Reader

    func testStdioIsolationRedirectsStrayStdoutWritesToStderr() throws {
        let inputPipe = Pipe()
        let protocolPipe = Pipe()
        let stderrPipe = Pipe()

        let channels = try MCPStdioIsolation.isolate(
            inputFD: inputPipe.fileHandleForReading.fileDescriptor,
            stdoutFD: protocolPipe.fileHandleForWriting.fileDescriptor,
            stderrFD: stderrPipe.fileHandleForWriting.fileDescriptor
        )
        defer { channels.closeOwnedDescriptors() }

        // A stray write to the original stdout descriptor now goes to stderrPipe!
        try MCPFramedLineWriter.writeAll(
            Data("stray log line\n".utf8),
            to: protocolPipe.fileHandleForWriting.fileDescriptor
        )

        // Protocol frames written to protocolOutputFD stay strictly on protocolPipe!
        let writer = MCPFramedLineWriter(fileDescriptor: channels.protocolOutputFD)
        try writer.writeFrame(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}".utf8))

        channels.closeOwnedDescriptors()
        try protocolPipe.fileHandleForWriting.close()
        try stderrPipe.fileHandleForWriting.close()
        try inputPipe.fileHandleForWriting.close()

        let protocolOutput = protocolPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrOutput = stderrPipe.fileHandleForReading.readDataToEndOfFile()

        XCTAssertEqual(
            String(data: protocolOutput, encoding: .utf8),
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n"
        )
        XCTAssertEqual(
            String(data: stderrOutput, encoding: .utf8),
            "stray log line\n"
        )
    }

    func testBoundedLineReaderHandlesOversizedFrameAndRecoversForNextLine() throws {
        let pipe = Pipe()
        let oversized = String(repeating: "a", count: 2500) + "\n"
        let valid = "{\"ok\":true}\r\n"
        let trailingWithoutNewline = "{\"last\":true}"

        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        try MCPFramedLineWriter.writeAll(Data((oversized + valid + trailingWithoutNewline).utf8), to: writeFD)
        try pipe.fileHandleForWriting.close()

        var reader = MCPBoundedLineReader(
            fileDescriptor: pipe.fileHandleForReading.fileDescriptor,
            maxLineBytes: 1024,
            chunkSize: 512
        )

        XCTAssertEqual(try reader.nextLine(), .oversized(limitBytes: 1024))
        XCTAssertEqual(try reader.nextLine(), .line(Data("{\"ok\":true}".utf8)))
        XCTAssertEqual(try reader.nextLine(), .line(Data("{\"last\":true}".utf8)))
        XCTAssertEqual(try reader.nextLine(), .eof)
    }

    func testFramedLineWriterRejectsEmbeddedNewlines() throws {
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let writer = MCPFramedLineWriter(fileDescriptor: pipe.fileHandleForWriting.fileDescriptor)
        XCTAssertThrowsError(try writer.writeFrame(Data("{\"a\":1}\n{\"b\":2}".utf8))) { error in
            XCTAssertEqual(error as? MCPTransportError, .embeddedNewlineInFrame)
        }
    }

    func testStdioServerRunnerEndToEndOverPipesWithFakeAdapter() async throws {
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()

        let fake = FakeMCPToolHandler()
        let logger = MCPDiagnosticLogger(fileDescriptor: errPipe.fileHandleForWriting.fileDescriptor)
        let config = MCPServerConfiguration(
            limits: MCPInputLimits(maxMessageBytes: 1500)
        )
        let server = MCPServer(handler: fake, configuration: config, logger: logger)
        let channels = MCPStdioChannels(
            inputFD: inPipe.fileHandleForReading.fileDescriptor,
            protocolOutputFD: outPipe.fileHandleForWriting.fileDescriptor,
            diagnosticFD: errPipe.fileHandleForWriting.fileDescriptor
        )
        let runner = MCPStdioServerRunner(
            server: server,
            channels: channels,
            maxMessageBytes: config.limits.maxMessageBytes,
            logger: logger
        )

        let messages = [
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"pipe-test\",\"version\":\"1.0\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            String(repeating: "x", count: 2000),
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"list_libraries\",\"arguments\":{}}}"
        ].joined(separator: "\n") + "\n"

        try MCPFramedLineWriter.writeAll(
            Data(messages.utf8),
            to: inPipe.fileHandleForWriting.fileDescriptor
        )
        try inPipe.fileHandleForWriting.close()

        try await runner.run()
        try outPipe.fileHandleForWriting.close()
        try errPipe.fileHandleForWriting.close()

        let rawOutput = outPipe.fileHandleForReading.readDataToEndOfFile()
        let lines = try XCTUnwrap(String(data: rawOutput, encoding: .utf8))
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty }

        XCTAssertEqual(lines.count, 3)

        let resp1 = try decodeJSONObject(String(lines[0]))
        XCTAssertEqual(resp1["id"], .int(1))
        XCTAssertEqual(resp1["result"]?.objectValue?["protocolVersion"]?.stringValue, "2025-11-25")

        let resp2 = try decodeJSONObject(String(lines[1]))
        XCTAssertEqual(resp2["id"], .null)
        XCTAssertEqual(
            resp2["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        let resp3 = try decodeJSONObject(String(lines[2]))
        XCTAssertEqual(resp3["id"], .int(2))
        XCTAssertEqual(resp3["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.listLibraries.count, 1)
    }

    // MARK: - Actual Subprocess Handshake & Fail-Closed Tests

    func testActualSubprocessVersionHelpAndUnknownOption() throws {
        let executableURL = try locateMCPExecutableURL()

        let versionResult = try runSubprocess(executableURL, arguments: ["--version"])
        XCTAssertEqual(versionResult.exitCode, 0)
        XCTAssertEqual(
            versionResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            "\(MCPServerInfo.defaultName) \(MCPServerInfo.defaultVersion)"
        )
        XCTAssertTrue(versionResult.stderr.isEmpty)

        let helpResult = try runSubprocess(executableURL, arguments: ["--help"])
        XCTAssertEqual(helpResult.exitCode, 0)
        XCTAssertTrue(helpResult.stdout.contains("neonink-mcp"))
        XCTAssertTrue(helpResult.stdout.contains("--state-url"))

        let badOptionResult = try runSubprocess(executableURL, arguments: ["--does-not-exist"])
        XCTAssertEqual(badOptionResult.exitCode, 2)
        XCTAssertTrue(badOptionResult.stdout.isEmpty)
        XCTAssertTrue(badOptionResult.stderr.contains("Unknown option"))
    }

    func testActualSubprocessHandshakeDiscoveryProtocolErrorsAndDefaultNoGrants() throws {
        let executableURL = try locateMCPExecutableURL()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-mcp-subprocess-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateURL = tempDir.appendingPathComponent("state.json", isDirectory: false)
        let sampleLibraryID = "11111111-1111-4111-8111-111111111111"

        let scriptLines = [
            // 1. Pre-initialize request -> -32002
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
            // 2. Malformed JSON -> -32700
            "{broken json",
            // 3. Initialize handshake
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"subprocess-test\",\"version\":\"1.0.0\"}}}",
            // Notification (no output expected)
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            // 4. Ping
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}",
            // 5. tools/list
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\"}",
            // 6. Invalid tool args (missing expected_revision) -> recoverable CallToolResult(isError: true, invalid_arguments)
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"update_section\",\"arguments\":{\"library_id\":\"\(sampleLibraryID)\",\"path\":\"notes.md\",\"section_id\":\"sec:1\",\"content\":\"## Hi\"}}}",
            // 7. Unknown tool -> JSON-RPC -32602
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"does_not_exist\",\"arguments\":{}}}",
            // 8. list_libraries with no grants -> empty list (no libraries shared by default)
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"list_libraries\",\"arguments\":{}}}",
            // 9. Access to unknown/unshared library fails closed with access_denied
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"list_documents\",\"arguments\":{\"library_id\":\"\(sampleLibraryID)\"}}}",
            // 10. Unknown method -> -32601
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"prompts/list\"}"
        ]
        let stdinPayload = scriptLines.joined(separator: "\n") + "\n"

        let result = try runSubprocess(
            executableURL,
            arguments: ["--state-url", stateURL.path],
            stdin: Data(stdinPayload.utf8)
        )

        XCTAssertEqual(result.exitCode, 0, "Subprocess stderr: \(result.stderr)")

        // Every single line on stdout must be valid JSON-RPC 2.0 (stdout is strictly protected)
        let outputLines = result.stdout
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty }
        XCTAssertEqual(outputLines.count, 10, "Expected 10 responses (notification emits none). Raw stdout: \(result.stdout)")

        let r1 = try decodeJSONObject(String(outputLines[0]))
        XCTAssertEqual(r1["id"], .int(1))
        XCTAssertEqual(r1["error"]?.objectValue?["code"]?.intValue, Int64(MCPJSONRPCErrorCode.serverNotInitialized.rawValue))

        let r2 = try decodeJSONObject(String(outputLines[1]))
        XCTAssertEqual(r2["id"], .null)
        XCTAssertEqual(r2["error"]?.objectValue?["code"]?.intValue, Int64(MCPJSONRPCErrorCode.parseError.rawValue))

        let r3 = try decodeJSONObject(String(outputLines[2]))
        XCTAssertEqual(r3["id"], .int(2))
        XCTAssertEqual(r3["result"]?.objectValue?["protocolVersion"]?.stringValue, "2025-11-25")
        XCTAssertEqual(r3["result"]?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue, "neonink-mcp")

        let r4 = try decodeJSONObject(String(outputLines[3]))
        XCTAssertEqual(r4["id"], .int(3))
        XCTAssertEqual(r4["result"], .object([:]))

        let r5 = try decodeJSONObject(String(outputLines[4]))
        XCTAssertEqual(r5["id"], .int(4))
        let toolNames = r5["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(toolNames?.count, 11)
        XCTAssertTrue(toolNames?.contains("request_review") == true)

        let r6 = try decodeJSONObject(String(outputLines[5]))
        XCTAssertEqual(r6["id"], .int(5))
        let invalidArgsResult = try XCTUnwrap(r6["result"]?.objectValue)
        XCTAssertEqual(invalidArgsResult["isError"]?.boolValue, true)
        let invalidArgsText = try XCTUnwrap(invalidArgsResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let invalidArgsJSON = try decodeJSONObject(invalidArgsText)
        XCTAssertEqual(invalidArgsJSON["error"]?.objectValue?["code"]?.stringValue, "invalid_arguments")

        let r7 = try decodeJSONObject(String(outputLines[6]))
        XCTAssertEqual(r7["id"], .int(6))
        XCTAssertEqual(r7["error"]?.objectValue?["code"]?.intValue, Int64(MCPJSONRPCErrorCode.invalidParams.rawValue))

        let r8 = try decodeJSONObject(String(outputLines[7]))
        XCTAssertEqual(r8["id"], .int(7))
        let listLibsResult = try XCTUnwrap(r8["result"]?.objectValue)
        XCTAssertEqual(listLibsResult["isError"]?.boolValue, false)
        let listLibsText = try XCTUnwrap(listLibsResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let listLibsJSON = try decodeJSONObject(listLibsText)
        XCTAssertEqual(listLibsJSON["libraries"]?.arrayValue, [])

        let r9 = try decodeJSONObject(String(outputLines[8]))
        XCTAssertEqual(r9["id"], .int(8))
        let deniedResult = try XCTUnwrap(r9["result"]?.objectValue)
        XCTAssertEqual(deniedResult["isError"]?.boolValue, true)
        let deniedText = try XCTUnwrap(deniedResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let deniedJSON = try decodeJSONObject(deniedText)
        XCTAssertEqual(deniedJSON["error"]?.objectValue?["code"]?.stringValue, "access_denied")

        let r10 = try decodeJSONObject(String(outputLines[9]))
        XCTAssertEqual(r10["id"], .int(9))
        XCTAssertEqual(r10["error"]?.objectValue?["code"]?.intValue, Int64(MCPJSONRPCErrorCode.methodNotFound.rawValue))

        // Running neonink-mcp without grants must not create state.json
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    // MARK: - Subprocess Helpers

    private struct SubprocessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runSubprocess(
        _ executableURL: URL,
        arguments: [String],
        stdin: Data? = nil
    ) throws -> SubprocessResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()

        if let stdin {
            try MCPFramedLineWriter.writeAll(stdin, to: inPipe.fileHandleForWriting.fileDescriptor)
        }
        try inPipe.fileHandleForWriting.close()

        let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return SubprocessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }

    private func locateMCPExecutableURL() throws -> URL {
        // Under SwiftPM (`swift test` and `swift test --skip-build`), executables live
        // in the same products directory as the `.xctest` bundle.
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            let candidate = bundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("neonink-mcp", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }

        // Fallback: walk up from this test file to the repo root and inspect `.build`.
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidates = [
                dir.appendingPathComponent(".build/debug/neonink-mcp"),
                dir.appendingPathComponent(".build/arm64-apple-macosx/debug/neonink-mcp"),
                dir.appendingPathComponent(".build/x86_64-apple-macosx/debug/neonink-mcp")
            ]
            for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }

        throw NSError(
            domain: "MCPStdioTransportAndSubprocessTests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not locate compiled neonink-mcp executable in SwiftPM build products."
            ]
        )
    }

    private func decodeJSONObject(_ text: String) throws -> [String: MCPJSONValue] {
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
        return try XCTUnwrap(decoded.objectValue)
    }
}
