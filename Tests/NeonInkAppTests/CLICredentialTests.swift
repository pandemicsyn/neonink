import Foundation
@testable import NeonInkCLI
@testable import NeonInkMCP
import Security
import XCTest

final class CLICredentialTests: XCTestCase {
    @MainActor
    func testCallRequiresToolBeforeStdin() async throws {
        do {
            _ = try await NeonInkCLI.run(["call", "--stdin"])
            XCTFail("Expected a missing tool error")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, "invalid_arguments")
            XCTAssertTrue(failure.message.contains("--help"))
        }
    }

    @MainActor
    func testDoctorReportsMissingToolsOnSeparateJSONChannels() async throws {
        let listener = MCPHTTPListener()
        let tools = Command.commands.map(\.tool).filter { $0 != "search" }.map { ["name": $0] }
        let port = try await listener.start(port: 0) { request, _ in
            guard let body = request.body,
                  let rpc = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = rpc["id"] as? String else { return .error(statusCode: 400, .invalidRequest("Expected request")) }
            let result: [String: Any] = rpc["method"] as? String == "tools/list" ? ["tools": tools] : ["libraries": []]
            let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            guard let data = try? JSONSerialization.data(withJSONObject: response) else {
                return .error(statusCode: 500, .invalidRequest("Invalid fixture"))
            }
            return .data(data, statusCode: 200, headers: ["Content-Type": "application/json"])
        }
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("NeonInkCLI")
        let run = await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["doctor", "--json"]
            process.environment = ["NEON_INK_MCP_PORT": String(port), "NEON_INK_MCP_TOKEN": LoopbackMCPClient.makeBearerToken()]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile(), errors.fileHandleForReading.readDataToEndOfFile())
        }.result
        await listener.stop()
        let (code, stdout, stderr) = try run.get()
        XCTAssertEqual(code, 69)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: stdout) as? [String: Any])
        XCTAssertEqual(report["missing_tools"] as? [String], ["search"])
        let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: stderr) as? [String: [String: String]])
        XCTAssertEqual(failure["error"]?["code"], "service_unavailable")
        XCTAssertFalse(try XCTUnwrap(failure["error"]?["message"]).isEmpty)
    }

    func testHelperConnectionUsesForwardedVariables() throws {
        let (port, token) = try Credentials.connection(environment: ["NEON_INK_MCP_TOKEN": "synthetic"])
        XCTAssertEqual(port, 7483)
        XCTAssertEqual(token, "synthetic")
        XCTAssertEqual(try Credentials.connection(environment: ["NEON_INK_MCP_TOKEN": "synthetic", "NEON_INK_MCP_PORT": "8123"]).0, 8123)
        XCTAssertEqual(try Credentials.connection(port: 9999, environment: ["NEON_INK_MCP_TOKEN": "synthetic", "NEON_INK_MCP_PORT": "8123"]).0, 9999)
        XCTAssertThrowsError(try Credentials.connection(port: 80, environment: ["NEON_INK_MCP_TOKEN": "synthetic"]))
        for port in ["", "80", "65536", "synthetic"] {
            XCTAssertThrowsError(try Credentials.connection(environment: ["NEON_INK_MCP_TOKEN": "synthetic", "NEON_INK_MCP_PORT": port]))
        }
        // An unexpanded placeholder counts as unset.
        for value in ["", "${NEON_INK_MCP_TOKEN}", "${env:NEON_INK_MCP_TOKEN}"] {
            XCTAssertNil(Credentials.forwardedToken(["NEON_INK_MCP_TOKEN": value]))
        }
        XCTAssertNil(Credentials.forwardedToken([:]))
    }

    func testTokenQueriesAndWritesStayOnThisDevice() {
        let query = Credentials.key(7483)
        XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
        for port in [7483, 8123] {
            let query = Credentials.key(port)
            #if DEBUG
                XCTAssertEqual(query[kSecAttrService] as? String, "app.neonink.NeonInk.cli.debug")
            #else
                XCTAssertEqual(query[kSecAttrService] as? String, "app.neonink.NeonInk.cli")
            #endif
            XCTAssertEqual(query[kSecAttrAccount] as? String, "127.0.0.1:\(port)", "Each port has its own token")
        }
        let attributes = Credentials.tokenAttributes("synthetic")
        XCTAssertEqual(attributes[kSecValueData] as? Data, Data("synthetic".utf8))
        XCTAssertEqual(attributes[kSecAttrSynchronizable] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}
