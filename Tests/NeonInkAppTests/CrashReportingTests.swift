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

    func testEventsHideTheHomeFolderAndNestedDetails() throws {
        let options = Options()
        CrashReporting.configurePrivacy(options)
        let note = NSHomeDirectory() + "/Notes/plan.md"

        // Sentry is never started, so this event stays here.
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: "Could not open \(note)")
        event.exceptions = [Exception(value: "Missing \(note)", type: "ReadError")]
        event.context = ["user info": ["path": note], "app": ["build": "412"]]
        let breadcrumb = Breadcrumb(level: .info, category: "document")
        breadcrumb.message = "Opened \(note)"
        breadcrumb.setData(value: note, key: "path")
        breadcrumb.setData(value: 3, key: "attempts")
        breadcrumb.setData(value: ["path": note], key: "request")
        event.breadcrumbs = [breadcrumb]

        let scrubbed = try XCTUnwrap(options.beforeSend?(event))
        XCTAssertEqual(scrubbed.message?.formatted, "Could not open ~/Notes/plan.md")
        XCTAssertEqual(scrubbed.exceptions?.map(\.value), ["Missing ~/Notes/plan.md"])
        XCTAssertNil(scrubbed.context?["user info"])
        XCTAssertNotNil(scrubbed.context?["app"])
        let kept = try XCTUnwrap(scrubbed.breadcrumbs?.first)
        XCTAssertEqual(kept.message, "Opened ~/Notes/plan.md")
        XCTAssertEqual(kept.data?["path"] as? String, "~/Notes/plan.md")
        XCTAssertEqual(kept.data?["attempts"] as? Int, 3)
        XCTAssertNil(kept.data?["request"])
    }

    @MainActor
    func testWaitingOnAnUpdateAlertIsNotReportedAsAHang() {
        let options = Options()
        CrashReporting.configurePrivacy(options)
        func event(_ mechanism: String) -> Event {
            let exception = Exception(value: "Test", type: "Test")
            exception.mechanism = Mechanism(type: mechanism)
            let event = Event(level: .error)
            event.exceptions = [exception]
            return event
        }
        let delegate = NeonInkAppDelegate()
        defer { CrashReporting.setUpdateAlertVisible(false) }

        XCTAssertNotNil(options.beforeSend?(event("AppHang")))
        delegate.standardUserDriverWillShowModalAlert()
        XCTAssertNil(options.beforeSend?(event("AppHang")))
        XCTAssertNotNil(options.beforeSend?(event("nsexception")))
        delegate.standardUserDriverDidShowModalAlert()
        XCTAssertNotNil(options.beforeSend?(event("AppHang")))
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
