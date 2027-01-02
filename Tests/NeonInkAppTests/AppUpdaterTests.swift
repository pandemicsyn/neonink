import Foundation
@testable import NeonInk
import NeonInkCore
import Sparkle
import Testing

@Suite("BetaUpdateSchedulePolicy")
struct BetaUpdateSchedulePolicyTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "app.neonink.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test
    func `Identifies signed beta builds only when feed URL and beta version are present`() {
        #expect(BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: [
            "SUFeedURL": "https://neonink.app/updates/appcast-arm64.xml",
            "NeonInkVersion": "1.0.0-beta.2"
        ]))
        #expect(!BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: [
            "NeonInkVersion": "1.0.0-beta.2"
        ]))
        #expect(!BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: [
            "SUFeedURL": "https://neonink.app/updates/appcast-arm64.xml",
            "NeonInkVersion": "1.0.0"
        ]))
        #expect(!BetaUpdateSchedulePolicy.isSignedBetaBuild(infoDictionary: [
            "SUFeedURL": "   ",
            "NeonInkVersion": "1.0.0-beta.2"
        ]))
    }

    @Test
    func `Only full beta versions opt in to the beta channel`() {
        var info = ["SUFeedURL": "https://neonink.app/updates/appcast-arm64.xml",
                    "CFBundleShortVersionString": "1.0.0"]
        #expect(BetaUpdateSchedulePolicy.allowedChannels(infoDictionary: info).isEmpty)
        for version in ["1.0.0", "1.0.0-beta.0", "1.0.0-beta.2-extra", "1.0-beta.1", "1.0.0-rc.1"] {
            info["NeonInkVersion"] = version
            #expect(BetaUpdateSchedulePolicy.allowedChannels(infoDictionary: info).isEmpty)
        }
        info["NeonInkVersion"] = "1.0.0-beta.12"
        #expect(BetaUpdateSchedulePolicy.allowedChannels(infoDictionary: info) == ["beta"])
    }

    @Test
    func `Sparkle orders legacy beta, stable patches and the next beta line`() {
        let builds = ["711", "1100.0.10", "1100.0.99", "1100.1.99", "1101.0.1", "1101.0.99"]
        let comparator = SUStandardVersionComparator()
        for (older, newer) in zip(builds, builds.dropFirst()) {
            #expect(comparator.compareVersion(older, toVersion: newer) == .orderedAscending)
        }
    }

    @Test
    func `Random intervals stay within 60-90 minutes and respect Sparkle minimum`() {
        let minVal = BetaUpdateSchedulePolicy.nextInterval(randomFraction: { -0.5 })
        let midVal = BetaUpdateSchedulePolicy.nextInterval(randomFraction: { 0.5 })
        let maxVal = BetaUpdateSchedulePolicy.nextInterval(randomFraction: { 1.5 })

        #expect(minVal == 3_600)
        #expect(midVal == 4_500)
        #expect(maxVal == 5_400)
        #expect(minVal >= BetaUpdateSchedulePolicy.sparkleMinimumInterval)

        // The app uses the default random source, so a constant would give every Mac the same schedule.
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let samples = (0..<50).compactMap { _ in
            BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
                isSignedBeta: true, automaticChecksEnabled: true, defaults: defaults,
                applyInterval: { defaults.set($0, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) }
            )
        }
        #expect(samples.count == 50)
        #expect(samples.allSatisfy { (3_600...5_400).contains($0) })
        #expect(Set(samples).count > 1)
    }

    @Test
    func `Applies and re-randomizes managed intervals while preserving user overrides`() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var applied: [TimeInterval] = []
        let first = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: true,
            automaticChecksEnabled: true,
            defaults: defaults,
            applyInterval: { interval in
                applied.append(interval)
                defaults.set(interval, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey)
            },
            randomFraction: { 0.25 }
        )
        #expect(first == 4_050)
        #expect(applied == [4_050])

        // Re-randomizing succeeds because stored value still matches managed value.
        let second = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: true,
            automaticChecksEnabled: true,
            defaults: defaults,
            applyInterval: { interval in
                applied.append(interval)
                defaults.set(interval, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey)
            },
            randomFraction: { 0.75 }
        )
        #expect(second == 4_950)
        #expect(applied == [4_050, 4_950])

        // Explicit user customization stops randomization.
        defaults.set(86_400, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey)
        #expect(BetaUpdateSchedulePolicy.isIntervalUserCustomized(defaults: defaults))
        let blocked = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: true,
            automaticChecksEnabled: true,
            defaults: defaults,
            applyInterval: { applied.append($0) },
            randomFraction: { 0.1 }
        )
        #expect(blocked == nil)
        #expect(applied == [4_050, 4_950])
        #expect(defaults.double(forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) == 86_400)
    }

    @Test
    func `Respects disabled automatic checks and cleans up managed beta interval on non-beta`() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var appliedCount = 0
        let disabledResult = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: true,
            automaticChecksEnabled: false,
            defaults: defaults,
            applyInterval: { _ in appliedCount += 1 },
            randomFraction: { 0.5 }
        )
        #expect(disabledResult == nil)
        #expect(appliedCount == 0)

        // Seed a managed beta interval, then launch a non-beta build.
        _ = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: true,
            automaticChecksEnabled: true,
            defaults: defaults,
            applyInterval: { defaults.set($0, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) },
            randomFraction: { 0.5 }
        )
        #expect(defaults.object(forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) != nil)

        let nonBeta = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: false,
            automaticChecksEnabled: true,
            defaults: defaults,
            applyInterval: { _ in appliedCount += 1 },
            randomFraction: { 0.5 }
        )
        #expect(nonBeta == nil)
        #expect(appliedCount == 0)
        #expect(defaults.object(forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) == nil)
        #expect(defaults.object(forKey: BetaUpdateSchedulePolicy.managedIntervalKey) == nil)
    }

    @Test
    func `A non-beta build keeps an interval the user chose`() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(4_500, forKey: BetaUpdateSchedulePolicy.managedIntervalKey)
        defaults.set(86_400, forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey)

        var appliedCount = 0
        let result = BetaUpdateSchedulePolicy.applyRandomizedIntervalIfEligible(
            isSignedBeta: false, automaticChecksEnabled: true, defaults: defaults,
            applyInterval: { _ in appliedCount += 1 }
        )
        #expect(result == nil)
        #expect(appliedCount == 0)
        #expect(defaults.double(forKey: BetaUpdateSchedulePolicy.scheduledCheckIntervalKey) == 86_400)
    }

    @Test
    func `Only re-randomizes after completed update checks without transport errors`() {
        #expect(BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(updateCheck: .updatesInBackground, error: nil))
        #expect(BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(updateCheck: .updates, error: nil))
        #expect(!BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(updateCheck: .updateInformation, error: nil))

        let noUpdateError = NSError(
            domain: SUSparkleErrorDomain,
            code: Int(SUError.noUpdateError.rawValue)
        )
        #expect(BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(updateCheck: .updatesInBackground, error: noUpdateError))

        let appcastError = NSError(
            domain: SUSparkleErrorDomain,
            code: Int(SUError.appcastError.rawValue)
        )
        #expect(!BetaUpdateSchedulePolicy.shouldRandomizeAfterCycle(updateCheck: .updatesInBackground, error: appcastError))
    }
}

@Suite("GentleUpdateReminders")
struct GentleUpdateReminderTests {
    @Test
    func `Builds gentle reminder only when Sparkle defers showing the update`() {
        let gentle = GentleUpdateReminderPolicy.nextReminder(
            handleShowingUpdate: false,
            version: "1.0.0-beta.2",
            build: "310"
        )
        #expect(gentle == AvailableUpdateReminder(version: "1.0.0-beta.2", build: "310"))
        #expect(gentle?.displayVersionLabel == "1.0 beta 2")
        #expect(gentle?.sidebarTitle == "Update available")
        #expect(gentle?.menuBarTitle == "Update Available (1.0 beta 2)…")

        let direct = GentleUpdateReminderPolicy.nextReminder(
            handleShowingUpdate: true,
            version: "1.0.0-beta.2",
            build: "310"
        )
        #expect(direct == nil)
    }

    @Test
    @MainActor
    func `Opening an available update triggers Sparkle without disturbing current document or reading anchor`() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-update-reminder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateURL = tmp.appendingPathComponent("state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: stateURL), autoLaunchRestore: false)
        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "notes/plan.md")
        store.currentDocumentID = docID
        store.currentLiveAnchor = ReadingAnchor(characterOffset: 420, scrollFraction: 0.42)

        let delegate = NeonInkAppDelegate()
        #expect(delegate.supportsGentleScheduledUpdateReminders)

        var sparkleOpenCount = 0
        delegate.bindUpdates(to: store) { sparkleOpenCount += 1 }

        store.availableUpdate = AvailableUpdateReminder(version: "1.0.0-beta.2", build: "310")
        store.openAvailableUpdate()

        #expect(sparkleOpenCount == 1)
        #expect(store.currentDocumentID == docID)
        #expect(store.currentLiveAnchor == ReadingAnchor(characterOffset: 420, scrollFraction: 0.42))

        delegate.standardUserDriverWillFinishUpdateSession()
        #expect(store.availableUpdate == nil)
    }
}

@Suite("WhatsNewReleaseNotesAndPrompt")
struct WhatsNewTests {
    @Test
    func `Compares release versions and formats display labels`() throws {
        let beta1 = try #require(ReleaseVersion(parsing: "1.0.0-beta.1"))
        let beta2 = try #require(ReleaseVersion(parsing: "1.0.0-beta.2"))
        let rc1 = try #require(ReleaseVersion(parsing: "1.0.0-rc.1"))
        let stable = try #require(ReleaseVersion(parsing: "1.0.0"))
        let patch = try #require(ReleaseVersion(parsing: "1.0.1-beta.1"))

        let beta0 = try #require(ReleaseVersion(parsing: "1.0.0-beta.0"))
        #expect(beta0 < stable)
        #expect(ReleaseVersion(parsing: "1.0") == stable)
        #expect(ReleaseVersion(parsing: "1.0.999999999999999999999999") == nil)
        #expect(ReleaseVersion(parsing: "1.0.0-beta.999999999999999999999999") == nil)
        #expect(beta1 < beta2)
        #expect(beta2 < rc1)
        #expect(rc1 < stable)
        #expect(stable < patch)
        #expect(beta1.displayLabel == "1.0 beta 1")
        #expect(stable.displayLabel == "1.0")
        #expect(patch.displayLabel == "1.0.1 beta 1")
    }

    @Test
    func `Oversized release notes retain the source and parser limit`() {
        let limit = DocumentLoader.defaultMaxRenderBytes
        let source = String(repeating: "a", count: limit + 1)
        let loaded = WhatsNewReleaseNotes.parseDocument(markdown: source, sourceURL: URL(fileURLWithPath: "/releases.md"))
        #expect(loaded.sourceText == source)
        #expect(loaded.fallbackReason == .parserRejected(actualBytes: limit + 1, limitBytes: limit))
        #expect(loaded.parseDiagnostics == ["Input exceeded parser limit (\(limit + 1) > \(limit) bytes)."])
    }

    @Test
    func `Only prose links change in release note examples`() {
        let link = "[guide](install.md)"
        let examples = "``\(link) with ` inside`` and `\(link)`\n\n~~~~markdown\n\(link)\n~~~~\n\n```\n\(link)\n```"
        let source = "Café \(link) and \(examples)"
        #expect(WhatsNewReleaseNotes.rewriteDocLinks(in: source) == "Café [guide](https://neonink.app/install/) and \(examples)")
    }

    @Test
    func `Release notes link to published guides and leave internal docs on GitHub`() {
        let reference = "[Markdown](../Sources/NeonInkDesktop/MarkdownGuide.md)"
        #expect(WhatsNewReleaseNotes.rewriteDocLinks(in: reference) == "[Markdown](https://neonink.app/markdown/)")
        let source = "[Tags](guides/tags.md#add-a-nested-tag) [Access](agents/access.md) [Ideas](features.md)"
        let expected = "[Tags](https://neonink.app/guides/tags/#add-a-nested-tag) [Access](https://neonink.app/agents/access/) " +
            "[Ideas](https://github.com/pandemicsyn/neonink/blob/main/docs/features.md)"
        #expect(WhatsNewReleaseNotes.rewriteDocLinks(in: source) == expected)
    }

    @Test
    func `Loads repo release notes with rewritten neonink.app doc links`() throws {
        let url = try #require(WhatsNewReleaseNotes.resolveSourceURL())
        let loaded = try WhatsNewReleaseNotes.loadDocument(from: url)

        #expect(loaded.id == WhatsNewReleaseNotes.documentID)
        #expect(loaded.canRenderRichMarkdown)
        #expect(loaded.parsedDocument != nil)
        #expect(!loaded.outline.isEmpty)
        #expect(loaded.sourceText.contains("https://neonink.app/install/#privacy-and-updates"))
        #expect(loaded.sourceText.contains("https://neonink.app/mcp/#set-up-access"))
        #expect(loaded.sourceText.contains("https://neonink.app/guides/tags/"))
        #expect(!loaded.sourceText.contains("](install.md"))
    }

    @Test
    @MainActor
    func `Shows sidebar entry once per upgrade and survives relaunch until opened or dismissed`() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-whats-new-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateURL = tmp.appendingPathComponent("state.json")
        let persistence = PersistenceStore(fileURL: stateURL)

        // 1. Fresh install on 1.0.0-beta.1: no sidebar prompt.
        let freshStore = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.1"
        )
        #expect(!freshStore.shouldShowWhatsNewSidebarEntry)
        freshStore.saveImmediately()

        // 2. Upgrade to 1.0.0-beta.2: shows dismissible sidebar entry.
        let upgradedStore = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.2"
        )
        #expect(upgradedStore.shouldShowWhatsNewSidebarEntry)
        #expect(upgradedStore.whatsNewVersionDisplayLabel == "1.0 beta 2")
        upgradedStore.saveImmediately()

        // 3. Relaunch on 1.0.0-beta.2 before opening/dismissing: still shows entry.
        let relaunchedBeforeDismiss = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.2"
        )
        #expect(relaunchedBeforeDismiss.shouldShowWhatsNewSidebarEntry)

        // 4. Dismiss clears it permanently for 1.0.0-beta.2.
        relaunchedBeforeDismiss.dismissWhatsNewSidebarEntry()
        #expect(!relaunchedBeforeDismiss.shouldShowWhatsNewSidebarEntry)

        let relaunchedAfterDismiss = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.2"
        )
        #expect(!relaunchedAfterDismiss.shouldShowWhatsNewSidebarEntry)

        // 5. Subsequent upgrade to 1.0.0-beta.3 shows it again; downgrade does not.
        let beta3Store = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.3"
        )
        #expect(beta3Store.shouldShowWhatsNewSidebarEntry)
        beta3Store.saveImmediately()

        let downgradedStore = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.2"
        )
        #expect(!downgradedStore.shouldShowWhatsNewSidebarEntry)
    }

    @Test
    @MainActor
    func `Opening What's New saves that the upgrade was seen`() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-whats-new-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let persistence = PersistenceStore(fileURL: tmp.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(lastSeenAppVersion: "1.0.0-beta.1"))

        let upgraded = AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: "1.0.0-beta.2")
        upgraded.saveImmediately()
        #expect(persistence.load().pendingWhatsNewVersion == "1.0.0-beta.2")

        // Nothing else saves between opening and this check.
        upgraded.openWhatsNew()
        let saved = persistence.load()
        #expect(saved.pendingWhatsNewVersion == nil)
        #expect(saved.lastSeenAppVersion == "1.0.0-beta.2")
        let relaunched = AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: "1.0.0-beta.2")
        #expect(!relaunched.shouldShowWhatsNewSidebarEntry)
    }

    @Test
    @MainActor
    func `Opening and closing What's New renders Markdown, preserves reading position, and never writes to user libraries`() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-whats-new-reader-\(UUID().uuidString)", isDirectory: true)
        let libraryDir = tmp.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let noteURL = libraryDir.appendingPathComponent("plan.md")
        try "# Plan\n\nKeep reading this paragraph.\n".write(to: noteURL, atomically: true, encoding: .utf8)
        let noteBefore = try Data(contentsOf: noteURL)
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: libraryDir.path).sorted()

        let stateURL = tmp.appendingPathComponent("state.json")
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(lastSeenAppVersion: "1.0.0-beta.1"))

        let store = AppStore(
            persistence: persistence,
            autoLaunchRestore: false,
            currentAppVersion: "1.0.0-beta.2"
        )
        #expect(store.shouldShowWhatsNewSidebarEntry)

        let library = try #require(store.addLibrary(url: libraryDir))
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let expectedAnchor = ReadingAnchor(characterOffset: 128, scrollFraction: 0.65)
        store.currentDocumentID = docID
        store.currentLiveAnchor = expectedAnchor

        store.openWhatsNew()
        await store.whatsNewRenderTask?.value

        #expect(store.isPresentingWhatsNew)
        #expect(!store.shouldShowWhatsNewSidebarEntry)
        #expect(store.whatsNewDocument != nil)
        #expect(store.whatsNewRenderedDocument != nil)
        #expect(store.currentDocumentID == docID)
        #expect(store.currentLiveAnchor == expectedAnchor)

        let revisionBeforeClose = store.scrollRequestRevision
        store.closeWhatsNew()

        #expect(!store.isPresentingWhatsNew)
        #expect(store.currentDocumentID == docID)
        #expect(store.currentLiveAnchor == expectedAnchor)
        #expect(store.pendingScrollTarget == .anchor(expectedAnchor))
        #expect(store.scrollRequestRevision == revisionBeforeClose + 1)

        let emptyDir = tmp.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        let empty = try #require(store.addLibrary(url: emptyDir))
        store.selectSidebar(.library(library.id))
        store.openWhatsNew()
        store.selectSidebar(.library(empty.id))
        #expect(!store.isPresentingWhatsNew)
        #expect(store.currentDocumentID == nil)

        // Confirm no files were created or modified in the user library folder.
        let afterEntries = try FileManager.default.contentsOfDirectory(atPath: libraryDir.path).sorted()
        #expect(afterEntries == beforeEntries)
        #expect(try Data(contentsOf: noteURL) == noteBefore)
    }
}

@Suite("App version display")
struct AppVersionDisplayTests {
    private let display = AppVersionDisplay(infoDictionary: [
        "NeonInkVersion": "1.0.0-beta.5",
        "CFBundleShortVersionString": "1.0.0",
        "CFBundleVersion": "588"
    ])

    @Test
    @MainActor
    func `Sparkle gets the app formatter through its standard driver delegate`() {
        let delegate: any SPUStandardUserDriverDelegate = NeonInkAppDelegate()
        #expect(delegate.standardUserDriverRequestsVersionDisplayer?() is AppVersionDisplay)
    }

    @Test
    func `Current version uses the installed beta even without a matching feed item`() {
        let sparkle: any SUVersionDisplay = display
        #expect(sparkle.formatBundleDisplayVersion?("1.0.0", withBundleVersion: "588", matchingUpdate: nil) == "1.0 beta 5")
        #expect(display.aboutPanelOptions[.applicationVersion] as? String == "1.0 beta 5")
        #expect(display.aboutPanelOptions[.version] == nil)
    }

    @Test
    func `Offers show both betas and distinguish rebuilds after formatting`() {
        let next = display.offerLabels(
            installedVersion: "1.0.0", installedBuild: "588",
            offeredVersion: "1.0.0-beta.6", offeredBuild: "589"
        )
        #expect(next.installed == "1.0 beta 5")
        #expect(next.offered == "1.0 beta 6")

        let rebuild = display.offerLabels(
            installedVersion: "1.0.0", installedBuild: "588",
            offeredVersion: "1.0 beta 5", offeredBuild: "589"
        )
        #expect(rebuild.installed == "1.0 beta 5 (588)")
        #expect(rebuild.offered == "1.0 beta 5 (589)")
    }

    @Test(arguments: [nil, "", "1.0.0", "1.0.0-beta.invalid", "unknown"] as [String?])
    func `Native version strings survive missing or unrecognized prerelease metadata`(_ version: String?) {
        let fallback = AppVersionDisplay(infoDictionary: version.map { ["NeonInkVersion": $0] } ?? [:])
        #expect(fallback.aboutPanelOptions.isEmpty)
        #expect(fallback.formatBundleDisplayVersion("1.0.0", withBundleVersion: "588", matchingUpdate: nil) == "1.0.0")
        let labels = fallback.offerLabels(
            installedVersion: "1.0.0", installedBuild: "588",
            offeredVersion: "Preview", offeredBuild: "589"
        )
        #expect(labels.installed == "1.0.0")
        #expect(labels.offered == "Preview")
    }
}
