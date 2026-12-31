import Foundation
@testable import NeonInk
import XCTest

final class UpdateSignupTests: XCTestCase {
    func testOnlyEmailIsSubmitted() throws {
        let request = try UpdateSignup.request(email: " delivered+mac@resend.dev  ")
        XCTAssertEqual(request.url?.absoluteString, "https://neonink.app/api/onboarding/signup")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["email": "delivered+mac@resend.dev"])
    }

    func testOnlyAcceptedCompletesSignup() {
        XCTAssertNil(UpdateSignup.errorMessage(status: 202))
        for status in [nil, 200, 400, 409, 429, 503] {
            XCTAssertNotNil(UpdateSignup.errorMessage(status: status))
        }
    }
}
