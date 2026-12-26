import Foundation
@testable import NeonInk
import SentrySwift
import XCTest

final class CrashReportingTests: XCTestCase {
    private let dsn = "https://key@example.invalid/1"

    func testDiagnosticsExcludeNetworkActivity() throws {
        let options = Options()
        CrashReporting.configurePrivacy(options)
        XCTAssertFalse(options.sendDefaultPii)
        XCTAssertFalse(options.enableNetworkTracking)
        XCTAssertFalse(options.enableNetworkBreadcrumbs)
        XCTAssertFalse(options.enableCaptureFailedRequests)
        XCTAssertTrue(options.tracePropagationTargets.isEmpty)

        let event = Event(level: .error)
        event.request = SentryRequest()
        let scrubbed = try XCTUnwrap(options.beforeSend?(event))
        XCTAssertNil(scrubbed.request)
    }

    func testNoDSNLeavesReportingOff() {
        XCTAssertNil(CrashReporting.configuration(info: [:], environment: [:]))
        XCTAssertNil(CrashReporting.configuration(info: ["NeonInkSentryDSN": "  "], environment: [:]))
    }

    func testSwiftRunUsesEnvironmentAndSamplesEveryTrace() throws {
        let config = try XCTUnwrap(CrashReporting.configuration(info: [:], environment: ["SENTRY_DSN": dsn]))
        XCTAssertEqual(config.dsn, dsn)
        XCTAssertEqual(config.environment, "development")
        XCTAssertEqual(config.release, "neonink@dev")
        XCTAssertEqual(config.tracesSampleRate, 1.0)
    }

    func testReleaseBundleSettingsWinOverEnvironment() throws {
        let info: [String: Any] = [
            "NeonInkSentryDSN": dsn,
            "NeonInkSentryEnvironment": "production",
            "NeonInkVersion": "0.2.0-beta.3",
            "CFBundleVersion": "412"
        ]
        let config = try XCTUnwrap(CrashReporting.configuration(
            info: info,
            environment: ["SENTRY_DSN": "https://other@example.invalid/2", "SENTRY_ENVIRONMENT": "development"]
        ))
        XCTAssertEqual(config.dsn, dsn)
        XCTAssertEqual(config.environment, "production")
        XCTAssertEqual(config.release, "neonink@0.2.0-beta.3+412")
        XCTAssertEqual(config.tracesSampleRate, 0.1)
    }

    func testRedactReplacesHomeDirectory() {
        XCTAssertEqual(
            CrashReporting.redact("Could not open /Users/sam/Notes/plan.md", home: "/Users/sam"),
            "Could not open ~/Notes/plan.md"
        )
        XCTAssertEqual(CrashReporting.redact("/tmp/a", home: "/"), "/tmp/a")
    }
}
