import Foundation
@testable import NeonInkCLI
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

    func testHelperConnectionUsesForwardedVariables() throws {
        let (port, token) = try Credentials.connection(environment: ["NEON_INK_MCP_TOKEN": "synthetic"])
        XCTAssertEqual(port, 7483)
        XCTAssertEqual(token, "synthetic")
        XCTAssertEqual(try Credentials.connection(environment: ["NEON_INK_MCP_TOKEN": "synthetic", "NEON_INK_MCP_PORT": "8123"]).0, 8123)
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
        let attributes = Credentials.tokenAttributes("synthetic")
        XCTAssertEqual(attributes[kSecAttrSynchronizable] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}
