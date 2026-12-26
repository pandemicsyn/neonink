import Foundation
@testable import NeonInkCLI
import Security
import XCTest

final class CLICredentialTests: XCTestCase {
    func testTokenQueriesAndWritesStayOnThisDevice() {
        let query = Credentials.key(7483)
        XCTAssertEqual(query[kSecAttrSynchronizable] as? Bool, false)
        let attributes = Credentials.tokenAttributes("synthetic")
        XCTAssertEqual(attributes[kSecAttrSynchronizable] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}
