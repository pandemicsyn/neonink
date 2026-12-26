import AppKit
import NeonInkCore
import Sparkle

/// Keep the numeric bundle and appcast builds for Sparkle's version comparison.
final class AppVersionDisplay: NSObject, SUVersionDisplay {
    private let installedLabel: String?

    init(infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        installedLabel = Self.prereleaseLabel(infoDictionary["NeonInkVersion"] as? String)
    }

    private static func prereleaseLabel(_ raw: String?) -> String? {
        guard let raw, let version = ReleaseVersion(parsing: raw),
              version.stage != nil, version.stageNumber != nil else { return nil }
        return version.displayLabel
    }

    var aboutPanelOptions: [NSApplication.AboutPanelOptionKey: Any] {
        // AppKit supplies the build from CFBundleVersion.
        installedLabel.map { [.applicationVersion: $0] } ?? [:]
    }

    func formatBundleDisplayVersion(
        _ bundleDisplayVersion: String,
        withBundleVersion bundleVersion: String,
        matchingUpdate: SUAppcastItem?
    ) -> String {
        installedLabel ?? bundleDisplayVersion
    }

    func formatUpdateVersion(
        fromUpdate update: SUAppcastItem,
        andBundleDisplayVersion bundleDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>,
        withBundleVersion bundleVersion: String
    ) -> String {
        let labels = offerLabels(
            installedVersion: bundleDisplayVersion.pointee as String,
            installedBuild: bundleVersion,
            offeredVersion: update.displayVersionString,
            offeredBuild: update.versionString
        )
        bundleDisplayVersion.pointee = labels.installed as NSString
        return labels.offered
    }

    func offerLabels(
        installedVersion: String,
        installedBuild: String,
        offeredVersion: String,
        offeredBuild: String
    ) -> (installed: String, offered: String) {
        let installed = installedLabel ?? installedVersion
        let offered = Self.prereleaseLabel(offeredVersion) ?? offeredVersion
        if installed == offered, installedBuild != offeredBuild {
            return ("\(installed) (\(installedBuild))", "\(offered) (\(offeredBuild))")
        }
        return (installed, offered)
    }
}

/// Schedules randomized 60–90 minute Sparkle checks for signed betas while
/// respecting Sparkle's 3600-second minimum and explicit user preferences.
enum BetaUpdateSchedulePolicy {
    static let sparkleMinimumInterval: TimeInterval = 3_600
    static let betaIntervalRange: ClosedRange<TimeInterval> = 3_600...5_400
    static let scheduledCheckIntervalKey = "SUScheduledCheckInterval"
    static let managedIntervalKey = "NeonInkManagedScheduledCheckInterval"

    static func allowedChannels(infoDictionary: [String: Any]) -> Set<String> {
        isSignedBetaBuild(infoDictionary: infoDictionary) ? ["beta"] : []
    }

    static func isSignedBetaBuild(infoDictionary: [String: Any]) -> Bool {
        guard let feedURL = infoDictionary["SUFeedURL"] as? String,
              !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let version = infoDictionary["NeonInkVersion"] as? String else {
            return false
        }
        return version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+-beta\.[1-9][0-9]*/) != nil
    }

    static func nextInterval(
        randomFraction: () -> Double = { Double.random(in: 0...1) }
    ) -> TimeInterval {
        let clamped = min(max(randomFraction(), 0), 1)
        let lower = max(betaIntervalRange.lowerBound, sparkleMinimumInterval)
        let upper = max(betaIntervalRange.upperBound, lower)
        let span = upper - lower
        let chosen = (lower + span * clamped).rounded()
        return min(max(chosen, sparkleMinimumInterval), upper)
    }

    static func isIntervalUserCustomized(defaults: UserDefaults) -> Bool {
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if argumentDomain[scheduledCheckIntervalKey] != nil {
            return true
        }
        guard let stored = defaults.object(forKey: scheduledCheckIntervalKey) else {
            return false
        }
        guard let storedNumber = stored as? NSNumber,
              let managedNumber = defaults.object(forKey: managedIntervalKey) as? NSNumber else {
            return true
        }
        return abs(storedNumber.doubleValue - managedNumber.doubleValue) >= 0.5
    }

    @discardableResult
    static func applyRandomizedIntervalIfEligible(
        isSignedBeta: Bool,
        automaticChecksEnabled: Bool,
        defaults: UserDefaults,
        applyInterval: (TimeInterval) -> Void,
        randomFraction: () -> Double = { Double.random(in: 0...1) }
    ) -> TimeInterval? {
        guard isSignedBeta else {
            if !isIntervalUserCustomized(defaults: defaults),
               defaults.object(forKey: managedIntervalKey) != nil {
                defaults.removeObject(forKey: scheduledCheckIntervalKey)
                defaults.removeObject(forKey: managedIntervalKey)
            }
            return nil
        }

        guard automaticChecksEnabled else {
            return nil
        }

        guard !isIntervalUserCustomized(defaults: defaults) else {
            return nil
        }

        let interval = nextInterval(randomFraction: randomFraction)
        defaults.set(interval, forKey: managedIntervalKey)
        applyInterval(interval)
        return interval
    }

    static func shouldRandomizeAfterCycle(
        updateCheck: SPUUpdateCheck,
        error: Error?
    ) -> Bool {
        switch updateCheck {
        case .updates, .updatesInBackground:
            break
        case .updateInformation:
            return false
        @unknown default:
            return false
        }

        guard let error else {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == SUSparkleErrorDomain
            && nsError.code == Int(SUError.noUpdateError.rawValue)
    }
}

public struct AvailableUpdateReminder: Equatable, Sendable {
    public let version: String
    public let build: String

    public init(version: String, build: String) {
        self.version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        self.build = build.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var displayVersionLabel: String {
        WhatsNewReleaseNotes.displayVersionLabel(for: version.isEmpty ? build : version) ?? ""
    }

    public var sidebarTitle: String {
        "Update available"
    }

    public var menuBarTitle: String {
        let label = displayVersionLabel
        return label.isEmpty ? "Update Available…" : "Update Available (\(label))…"
    }
}

/// Maps Sparkle's update presentation decision to Neon Ink's quiet sidebar and menu bar reminder.
enum GentleUpdateReminderPolicy {
    static func nextReminder(
        handleShowingUpdate: Bool,
        version: String,
        build: String
    ) -> AvailableUpdateReminder? {
        guard !handleShowingUpdate else {
            return nil
        }
        return AvailableUpdateReminder(version: version, build: build)
    }
}
