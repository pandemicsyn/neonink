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

    func testTokenQueriesAndWritesStayOnThisDevice() {
        let query = Credentials.key(7483)
        XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
        let attributes = Credentials.tokenAttributes("synthetic")
        XCTAssertEqual(attributes[kSecAttrSynchronizable] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}
