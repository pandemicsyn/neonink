import Foundation
import SentrySwift
import Synchronization

/// Sends crashes, selected handled errors, render traces and logs to Sentry.
///
/// Reporting is on by default and can be turned off in Settings. Events never carry document text,
/// library or file paths, or `NSError` user info: handled errors are reduced to their domain and code,
/// and `beforeSend` redacts the home directory from anything the SDK captures on its own.
@MainActor
enum CrashReporting {
    static let enabledDefaultsKey = "NeonInkCrashReportingEnabled"

    private nonisolated static let updateAlertVisible = Mutex(false)

    /// Sparkle runs its alerts inside a main queue block, so the queue stops until someone answers.
    /// Sentry reads that wait as an app hang.
    nonisolated static func setUpdateAlertVisible(_ visible: Bool) {
        updateAlertVisible.withLock { $0 = visible }
    }

    private nonisolated static func isUpdateAlertWait(_ event: Event) -> Bool {
        event.exceptions?.first?.mechanism?.type == "AppHang" && updateAlertVisible.withLock { $0 }
    }

    struct Configuration: Equatable {
        var dsn: String
        var environment: String
        var release: String
        var tracesSampleRate: Double
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledDefaultsKey)
        if enabled {
            start()
        } else if SentrySDK.isEnabled {
            SentrySDK.close()
        }
    }

    static func startIfEnabled() {
        if isEnabled {
            start()
        }
    }

    /// Reads the DSN from the bundle written by `script/release_macos.py`, falling back to the
    /// `SENTRY_DSN` environment variable for `swift run`. Returns `nil` when neither is set.
    nonisolated static func configuration(
        info: [String: Any],
        environment env: [String: String]
    ) -> Configuration? {
        func value(_ infoKey: String, _ envKey: String) -> String? {
            let raw = (info[infoKey] as? String) ?? env[envKey]
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let dsn = value("NeonInkSentryDSN", "SENTRY_DSN") else { return nil }
        let environment = value("NeonInkSentryEnvironment", "SENTRY_ENVIRONMENT") ?? "development"
        var release = "neonink@dev"
        if let version = info["NeonInkVersion"] as? String {
            release = "neonink@\(version)"
            if let build = info["CFBundleVersion"] as? String {
                release += "+\(build)"
            }
        }
        return Configuration(
            dsn: dsn,
            environment: environment,
            release: release,
            tracesSampleRate: environment == "development" ? 1.0 : 0.1
        )
    }

    /// Replaces the home directory with `~` so user names and note locations stay on the Mac.
    nonisolated static func redact(_ text: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, home != "/" else { return text }
        return text.replacingOccurrences(of: home, with: "~")
    }

    /// Reports a failure without its message or user info, which can contain file names.
    static func record(_ error: any Error, operation: String) {
        guard SentrySDK.isEnabled else { return }
        let nsError = error as NSError
        let sanitized = NSError(domain: nsError.domain, code: nsError.code)
        SentrySDK.capture(error: sanitized) { scope in
            scope.setTag(value: operation, key: "operation")
        }
    }

    /// Starts a transaction around rendering one document. Call `finish` on the result.
    static func beginRender(byteCount: Int) -> RenderTrace? {
        guard SentrySDK.isEnabled else { return nil }
        let transaction = SentrySDK.startTransaction(name: "Render document", operation: "ui.render")
        transaction.setData(value: byteCount, key: "document.bytes")
        return RenderTrace(transaction: transaction, byteCount: byteCount)
    }

    struct RenderTrace {
        fileprivate let transaction: any Span
        fileprivate let byteCount: Int
        fileprivate let started = ContinuousClock.now

        /// Finishes the transaction and logs renders slow enough for a reader to notice.
        @MainActor
        func finish(cancelled: Bool) {
            transaction.finish(status: cancelled ? .cancelled : .ok)
            let elapsed = ContinuousClock.now - started
            guard !cancelled, elapsed > .seconds(1) else { return }
            let milliseconds = Int(elapsed / .milliseconds(1))
            SentrySDK.logger.warn("Slow document render", attributes: [
                "render.duration_ms": milliseconds,
                "document.bytes": byteCount
            ])
        }
    }

    private static func start() {
        guard !SentrySDK.isEnabled,
              let config = configuration(
                  info: Bundle.main.infoDictionary ?? [:],
                  environment: ProcessInfo.processInfo.environment
              ) else { return }
        SentrySDK.start { options in
            options.dsn = config.dsn
            options.environment = config.environment
            options.releaseName = config.release
            // `swift run` has no Info.plist, so the SDK can't infer the executable name.
            options.add(inAppInclude: "NeonInk")
            configurePrivacy(options)
            options.enableUncaughtNSExceptionReporting = true
            options.tracesSampleRate = NSNumber(value: config.tracesSampleRate)
            // File I/O spans would name the notes being read.
            options.enableFileIOTracing = false
            options.enableCoreDataTracing = false
            options.beforeBreadcrumb = { breadcrumb in
                scrub(breadcrumb)
            }
            options.beforeSendLog = { log in
                log.body = redact(log.body)
                return log
            }
        }
    }

    /// Article URLs and search requests can identify what someone is reading.
    nonisolated static func configurePrivacy(_ options: Options) {
        options.sendDefaultPii = false
        options.enableNetworkTracking = false
        options.enableNetworkBreadcrumbs = false
        options.enableCaptureFailedRequests = false
        options.tracePropagationTargets = []
        options.beforeSend = { event in
            isUpdateAlertWait(event) ? nil : scrub(event)
        }
    }

    private nonisolated static func scrub(_ event: Event) -> Event {
        event.request = nil
        event.context?.removeValue(forKey: "user info")
        if let message = event.message {
            event.message = SentryMessage(formatted: redact(message.formatted))
        }
        event.exceptions?.forEach { exception in
            exception.value = exception.value.map { redact($0) }
            scrub(exception.stacktrace)
        }
        event.threads?.forEach { scrub($0.stacktrace) }
        scrub(event.stacktrace)
        // Image paths name the user when the app runs from their home folder.
        // Sentry matches debug files by UUID, so redacting the path keeps symbolication.
        event.debugMeta?.forEach { image in
            image.codeFile = image.codeFile.map { redact($0) }
        }
        event.breadcrumbs?.forEach { scrub($0) }
        return event
    }

    private nonisolated static func scrub(_ stacktrace: SentryStacktrace?) {
        stacktrace?.frames.forEach { frame in
            frame.package = frame.package.map { redact($0) }
            frame.fileName = frame.fileName.map { redact($0) }
        }
    }

    /// Redacts text values and drops nested ones, such as request details, that could hold paths.
    @discardableResult
    private nonisolated static func scrub(_ breadcrumb: Breadcrumb) -> Breadcrumb {
        breadcrumb.message = breadcrumb.message.map { redact($0) }
        for (key, value) in breadcrumb.data ?? [:] {
            switch value {
            case let text as String:
                breadcrumb.setData(value: redact(text), key: key)
            case is NSNumber:
                break
            default:
                breadcrumb.setData(value: nil, key: key)
            }
        }
        return breadcrumb
    }
}
