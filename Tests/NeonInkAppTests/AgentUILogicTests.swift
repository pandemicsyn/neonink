import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkMCP
import XCTest

@MainActor
final class AgentUILogicTests: XCTestCase {
    func testCLIInstallPreservesOtherFilesAndRepairsMovedAppLink() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let app = home.appendingPathComponent("Neon Ink.app")
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let link = home.appendingPathComponent(".local/bin/neonink")
        let files = FileManager.default
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(files.createFile(atPath: helper.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        XCTAssertEqual(CLIInstallation.helper(app: app), helper)
        XCTAssertNil(CLIInstallation.helper(app: home.appendingPathComponent("Moved.app")))
        let translocated = home.appendingPathComponent("AppTranslocation/Neon Ink.app")
        try files.createDirectory(at: translocated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: app, to: translocated)
        XCTAssertNil(CLIInstallation.helper(app: translocated))
        try Data("existing".utf8).write(to: link)
        _ = CLIInstallation.install(app: app, home: home)
        XCTAssertEqual(try Data(contentsOf: link), Data("existing".utf8))
        try files.removeItem(at: link)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "/old/Neon Ink.app/Contents/Helpers/neonink")
        for _ in 0..<2 {
            _ = CLIInstallation.install(app: app, home: home)
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), helper.path)
        }
    }

    // MARK: - Port Validation

    func testPortValidatorAcceptsValidNonPrivilegedPorts() {
        XCTAssertEqual(AgentServerPortValidator.validate("1024"), .valid(1024))
        XCTAssertEqual(AgentServerPortValidator.validate("24242"), .valid(24242))
        XCTAssertEqual(AgentServerPortValidator.validate("65535"), .valid(65535))
        XCTAssertEqual(AgentServerPortValidator.validate("  8080 \n"), .valid(8080))
        XCTAssertNil(AgentServerPortValidator.helperMessage(for: .valid(8080)))
    }

    func testPortValidatorRejectsEmptyInvalidAndOutOfRangePorts() {
        XCTAssertEqual(AgentServerPortValidator.validate(""), .empty)
        XCTAssertEqual(AgentServerPortValidator.validate("   "), .empty)
        XCTAssertNotNil(AgentServerPortValidator.helperMessage(for: .empty))

        XCTAssertEqual(AgentServerPortValidator.validate("abc"), .invalidFormat)
        XCTAssertEqual(AgentServerPortValidator.validate("24242.5"), .invalidFormat)
        XCTAssertEqual(AgentServerPortValidator.validate("12a4"), .invalidFormat)
        XCTAssertNotNil(AgentServerPortValidator.helperMessage(for: .invalidFormat))

        XCTAssertEqual(AgentServerPortValidator.validate("0"), .outOfRange(0))
        XCTAssertEqual(AgentServerPortValidator.validate("80"), .outOfRange(80))
        XCTAssertEqual(AgentServerPortValidator.validate("1023"), .outOfRange(1023))
        XCTAssertEqual(AgentServerPortValidator.validate("65536"), .outOfRange(65536))
        XCTAssertEqual(AgentServerPortValidator.validate("-1"), .outOfRange(-1))
        XCTAssertNotNil(AgentServerPortValidator.helperMessage(for: .outOfRange(80)))
    }

    func testPortValidatorCanApplyRespectsBusyUnchangedAndValidity() {
        XCTAssertTrue(AgentServerPortValidator.canApply(draft: "24243", currentPort: 24242, isBusy: false))
        XCTAssertFalse(AgentServerPortValidator.canApply(draft: "24242", currentPort: 24242, isBusy: false))
        XCTAssertFalse(AgentServerPortValidator.canApply(draft: "24243", currentPort: 24242, isBusy: true))
        XCTAssertFalse(AgentServerPortValidator.canApply(draft: "80", currentPort: 24242, isBusy: false))
        XCTAssertFalse(AgentServerPortValidator.canApply(draft: "invalid", currentPort: 24242, isBusy: false))
    }

    // MARK: - Service Status & Menu Bar Presentation

    func testSpendingNoticeStatesTheExistingChoiceAndWhatPausesIt() {
        func notice(_ names: [String], disconnected: Int = 0, unreadable: Bool = false, limit: Bool = false, serving: Bool = true) -> String {
            AgentServicePresentation.spendingNotice(
                libraryNames: names, disconnected: disconnected, settingsUnreadable: unreadable, limitReached: limit, serving: serving
            )
        }
        XCTAssertTrue(notice([]).hasPrefix("Agents can’t spend Exa credits"))
        XCTAssertEqual(notice([], serving: false), notice([]))
        let one = notice(["Notes"])
        XCTAssertTrue(one.hasPrefix("Exa spending is on for Notes."))
        XCTAssertTrue(one.contains("even with Read Only access"))
        XCTAssertTrue(notice(["Notes", "Notes"]).hasPrefix("Exa spending is on for 2 shared libraries."))
        XCTAssertEqual(notice(["Notes"], serving: false), one + " Agents can’t search until the server is running.")
        XCTAssertEqual(
            notice(["Notes"], limit: true, serving: false),
            one + " Searches are paused because they would exceed this month’s limit."
        )
        let offline = notice([], disconnected: 1)
        XCTAssertTrue(offline.hasPrefix("Exa spending is on for 1 offline library."))
        let mixed = notice(["Notes"], disconnected: 2)
        XCTAssertTrue(mixed.hasPrefix("Exa spending is on for Notes and 2 offline libraries."))
        for message in [offline, mixed] {
            XCTAssertTrue(message.contains("same folder comes back online"))
            XCTAssertTrue(message.contains("Reconnect Folder turns off agent access and spending"))
            XCTAssertTrue(message.contains("even with Read Only access"))
        }
        XCTAssertFalse(one.contains("Reconnect Folder"))
        // Unreadable settings block every search, whatever was saved.
        XCTAssertTrue(notice(["Notes"], unreadable: true).contains("agents can’t use Exa"))

        let reach = LibrarySharingViewLogic.reach(spending: false)
        XCTAssertTrue(reach.contains("Claude Desktop"))
        XCTAssertTrue(reach.contains("Replacing the token doesn’t change library access"))
        XCTAssertFalse(reach.contains("Exa"))
        XCTAssertTrue(LibrarySharingViewLogic.reach(spending: true).hasPrefix(reach + " Agents can also spend your Exa credits"))
    }

    func testStatusToneAndMenuBarSymbolReflectServerState() {
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: false,
                isRunning: false,
                isPaused: false,
                isBusy: false,
                errorMessage: nil
            ),
            .inactive
        )
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: true,
                isRunning: true,
                isPaused: false,
                isBusy: false,
                errorMessage: nil
            ),
            .running
        )
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: true,
                isRunning: true,
                isPaused: true,
                isBusy: false,
                errorMessage: nil
            ),
            .paused
        )
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: true,
                isRunning: false,
                isPaused: false,
                isBusy: true,
                errorMessage: "Ignored while busy"
            ),
            .busy
        )
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: true,
                isRunning: false,
                isPaused: false,
                isBusy: false,
                errorMessage: "Port already in use"
            ),
            .error
        )

        XCTAssertEqual(
            AgentServicePresentation.menuBarSymbolName(
                enabled: true,
                isRunning: true,
                isPaused: false,
                isBusy: false,
                errorMessage: nil
            ),
            "dot.radiowaves.left.and.right"
        )
        XCTAssertEqual(
            AgentServicePresentation.menuBarSymbolName(
                enabled: true,
                isRunning: true,
                isPaused: true,
                isBusy: false,
                errorMessage: nil
            ),
            "pause.circle"
        )
        XCTAssertEqual(
            AgentServicePresentation.menuBarSymbolName(
                enabled: true,
                isRunning: false,
                isPaused: false,
                isBusy: false,
                errorMessage: "Keychain locked"
            ),
            "exclamationmark.triangle"
        )
    }

    func testMenuBarStatusSummaryAndSubscriptionsPluralization() {
        XCTAssertEqual(AgentServicePresentation.subscriptionsLabel(count: 0), "0 active subscriptions")
        XCTAssertEqual(AgentServicePresentation.subscriptionsLabel(count: 1), "1 active subscription")
        XCTAssertEqual(AgentServicePresentation.subscriptionsLabel(count: 3), "3 active subscriptions")
        XCTAssertEqual(AgentServicePresentation.subscriptionsLabel(count: -2), "0 active subscriptions")

        XCTAssertEqual(
            AgentServicePresentation.menuBarStatusSummary(statusText: "Running on 127.0.0.1:24242", activeSubscriptions: 0),
            "Running on 127.0.0.1:24242"
        )
        XCTAssertEqual(
            AgentServicePresentation.menuBarStatusSummary(statusText: "Running", activeSubscriptions: 1),
            "Running · 1 active subscription"
        )
        XCTAssertEqual(
            AgentServicePresentation.menuBarStatusSummary(statusText: "   ", activeSubscriptions: 2),
            "MCP Server · 2 active subscriptions"
        )

        XCTAssertEqual(AgentServicePresentation.reviewInboxMenuTitle(pendingCount: 0), "Inbox")
        XCTAssertEqual(AgentServicePresentation.reviewInboxMenuTitle(pendingCount: 4), "Inbox (4)")
        XCTAssertEqual(AgentServicePresentation.reviewInboxMenuTitle(pendingCount: -1), "Inbox")
    }

    func testSharedLibrariesSummaryAndLibraryStatusBadges() {
        let libA = LibraryRecord(displayName: "Notes", rootPath: "/tmp/notes")
        let libB = LibraryRecord(displayName: "Project", rootPath: "/tmp/project")

        func scope(_ statuses: [UUID: MCPGrantStatus], serving: Bool = true,
                   offline: Set<UUID> = [], error: String? = nil) -> AgentServicePresentation.SharingScope {
            AgentServicePresentation.sharingScope(
                libraries: [libA, libB], grantStatuses: statuses, offlineLibraryIDs: offline,
                storeErrorMessage: error, serving: serving
            )
        }
        XCTAssertEqual(scope([:]).label, "0 libraries shared")
        let grants: [UUID: MCPGrantStatus] = [libA.id: .active(.readOnly), libB.id: .active(.readWrite)]
        XCTAssertEqual(scope(grants).label, "2 libraries shared")
        XCTAssertEqual(scope(grants).detail, "Pause stops all clients and keeps your permissions.")
        let setup = AgentServicePresentation.setupStep(for: .generic)
        XCTAssertTrue(setup.contains(MCPClientConfiguration.tokenEnvironmentVariable))
        XCTAssertTrue(setup.contains("Authorization"))
        XCTAssertTrue(setup.contains("Bearer"))
        XCTAssertEqual(scope(grants, offline: [libA.id]).label, "1 library shared")
        XCTAssertEqual(scope(grants, error: "unavailable").accessibleCount, 0)
        XCTAssertEqual(scope(grants, serving: false).accessibleCount, 0)
        XCTAssertTrue(scope(grants, serving: false).detail.contains("2 saved permissions"))
        XCTAssertEqual(scope([libA.id: .invalidatedRootMismatch(configuredLevel: .readOnly)]).accessibleCount, 0)
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(grantStatus: .active(.readOnly), isOffline: false,
                                                        storeErrorMessage: nil, serving: false),
            .init(label: "Inactive · Read Only", tone: .neutral)
        )
        for client in MCPClientConfiguration.allCases {
            XCTAssertFalse(AgentServicePresentation.setupStep(for: client).isEmpty)
            XCTAssertTrue(AgentServicePresentation.tokenStep(for: client).contains(MCPClientConfiguration.tokenEnvironmentVariable))
            XCTAssertTrue(client.snippet(port: 7483, helper: "/neonink").contains(MCPClientConfiguration.tokenEnvironmentVariable))
        }
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .off,
                isOffline: false,
                storeErrorMessage: nil
            ),
            .init(label: "Off", tone: .neutral)
        )
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .active(.readWrite),
                isOffline: false,
                storeErrorMessage: nil
            ),
            .init(label: "Read & Write", tone: .active)
        )
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .invalidatedRootMismatch(configuredLevel: .readOnly),
                isOffline: false,
                storeErrorMessage: nil
            ),
            .init(label: "Blocked", tone: .warning)
        )
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .active(.readOnly),
                isOffline: true,
                storeErrorMessage: nil
            ),
            .init(label: "Offline", tone: .warning)
        )
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .active(.readOnly),
                isOffline: false,
                storeErrorMessage: "Corrupt grant store"
            ),
            .init(label: "Blocked", tone: .warning)
        )
    }

    // MARK: - Activity Formatting

    func testActivityFormattingCategoriesOperationLabelsAndTimestamps() {
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 200), .success)
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 204), .success)
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 401), .clientError)
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 409), .clientError)
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 503), .serverError)
        XCTAssertEqual(AgentActivityFormatting.statusCategory(for: 302), .other)

        XCTAssertEqual(
            AgentActivityFormatting.operationLabel(method: "tools/call", tool: "read_section"),
            "tools/call · read_section"
        )
        XCTAssertEqual(
            AgentActivityFormatting.operationLabel(method: "tools/list", tool: nil),
            "tools/list"
        )
        XCTAssertEqual(
            AgentActivityFormatting.operationLabel(method: "tools/list", tool: "  "),
            "tools/list"
        )
        XCTAssertEqual(
            AgentActivityFormatting.operationLabel(method: " ", tool: nil),
            "Request"
        )

        let fixedDate = Date(timeIntervalSince1970: 3661) // 01:01:01 UTC
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(AgentActivityFormatting.timestampText(fixedDate, timeZone: utc), "01:01:01")
    }

    // MARK: - App Lifecycle Policy & Coordinators

    func testLifecyclePolicyDefersTerminationWhenCleanupOrServerActive() {
        XCTAssertFalse(
            AppLifecyclePolicy.shouldDeferTermination(
                hasPendingLibraryRemovalCleanup: false,
                agentServerIsRunning: false,
                agentServerIsBusy: false
            )
        )
        XCTAssertTrue(
            AppLifecyclePolicy.shouldDeferTermination(
                hasPendingLibraryRemovalCleanup: true,
                agentServerIsRunning: false,
                agentServerIsBusy: false
            )
        )
        XCTAssertTrue(
            AppLifecyclePolicy.shouldDeferTermination(
                hasPendingLibraryRemovalCleanup: false,
                agentServerIsRunning: true,
                agentServerIsBusy: false
            )
        )
        XCTAssertTrue(
            AppLifecyclePolicy.shouldDeferTermination(
                hasPendingLibraryRemovalCleanup: false,
                agentServerIsRunning: false,
                agentServerIsBusy: true
            )
        )
    }

    func testSettingsLaunchArguments() {
        XCTAssertEqual(NeonInkSettingsTab.allCases, [.reading, .appearance, .privacy, .agents, .research])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("Exa budget") }, [.research])
        XCTAssertEqual(NeonInkSettingsTab.privacy.title, "Privacy")
        for alias in ["General", "icon", "app icon", "themes"] {
            XCTAssertEqual(NeonInkSettingsTab.fromLaunchArgument(alias), .appearance)
        }
        for alias in ["Privacy & Reports", "reports", "HTML"] {
            XCTAssertEqual(NeonInkSettingsTab.fromLaunchArgument(alias), .privacy)
        }
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("Dock icon") }, [.appearance])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("landscape motion") }, [.appearance])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("HTML files") }, [.privacy])
        for tab in NeonInkSettingsTab.allCases {
            XCTAssertEqual(NeonInkSettingsTab.fromLaunchArgument(tab.title), tab)
            XCTAssertTrue(tab.matches(tab.title))
            XCTAssertTrue(tab.matches("  "))
        }
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("HTML JavaScript") }, [.privacy])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("font size") }, [.reading])
        for query in ["mcp", "Claude", "Claude Desktop", "extension"] {
            XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches(query) }, [.agents])
        }
        XCTAssertNil(AppLifecyclePolicy.parseInitialSettingsTab(arguments: ["NeonInk"]))
        XCTAssertNil(AppLifecyclePolicy.parseInitialSettingsTab(arguments: ["NeonInk", "--open-settings"]))
        XCTAssertNil(AppLifecyclePolicy.parseInitialSettingsTab(arguments: ["NeonInk", "--open-settings", "unknown"]))
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialSettingsTab(arguments: ["NeonInk", "--open-settings", "agents"]),
            .agents
        )
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialSettingsTab(arguments: ["NeonInk", "--open-settings", "Appearance"]),
            .appearance
        )

        XCTAssertNil(AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk"]))
        XCTAssertNil(AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane"]))
        XCTAssertNil(AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane", "unknown"]))
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane", "inbox"]),
            .reviewInbox
        )
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane", "recently-changed"]),
            .recentlyChanged
        )
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane", "search"]),
            .search
        )
        XCTAssertEqual(
            AppLifecyclePolicy.parseInitialMiddlePane(arguments: ["NeonInk", "--open-pane", "documents"]),
            .documents
        )
    }

    func testAppSceneCoordinatorStartsServiceOnceAndRoutesScenes() async {
        let coordinator = AppSceneCoordinator()
        XCTAssertEqual(coordinator.selectedSettingsTab, .reading)
        XCTAssertFalse(coordinator.openMainWindow())

        var openedMainCount = 0
        coordinator.registerMainWindow { openedMainCount += 1 }
        XCTAssertTrue(coordinator.openMainWindow())
        XCTAssertEqual(openedMainCount, 1)

        var startCount = 0
        coordinator.startAgentServiceOnce {
            startCount += 1
        }
        coordinator.startAgentServiceOnce {
            startCount += 1
        }

        await Task.yield()
        XCTAssertTrue(coordinator.hasStartedAgentService)
        XCTAssertEqual(startCount, 1)

        XCTAssertEqual(coordinator.consumeInitialSettingsTabIfNeeded(.agents), .agents)
        XCTAssertNil(coordinator.consumeInitialSettingsTabIfNeeded(.agents))
    }

    func testBoundedTerminationRepliesOnceWhenCleanupCompletesBeforeTimeout() async {
        let coordinator = AppSceneCoordinator()
        var replyCount = 0
        let replied = expectation(description: "replied after fast cleanup")

        let started = coordinator.beginBoundedTermination(
            timeout: .seconds(5),
            cleanup: {
                try? await Task.sleep(for: .milliseconds(20))
            },
            reply: {
                replyCount += 1
                replied.fulfill()
            }
        )

        XCTAssertTrue(started)
        XCTAssertFalse(
            coordinator.beginBoundedTermination(
                timeout: .seconds(5),
                cleanup: {},
                reply: { replyCount += 1 }
            )
        )

        await fulfillment(of: [replied], timeout: 1.0)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(replyCount, 1)
        XCTAssertTrue(coordinator.hasRepliedToTermination)
    }

    func testBoundedTerminationRepliesOnceOnTimeoutEvenWhenCleanupIgnoresCancellation() async {
        let coordinator = AppSceneCoordinator()
        var replyCount = 0
        let replied = expectation(description: "replied on timeout")

        let started = coordinator.beginBoundedTermination(
            timeout: .milliseconds(60),
            cleanup: {
                // Deliberately ignore Task cancellation using a non-cooperative continuation
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        continuation.resume()
                    }
                }
            },
            reply: {
                replyCount += 1
                replied.fulfill()
            }
        )

        XCTAssertTrue(started)
        await fulfillment(of: [replied], timeout: 1.0)
        XCTAssertEqual(replyCount, 1)

        // Wait past the delayed non-cooperative cleanup completion to verify no duplicate reply occurs.
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(replyCount, 1)
    }
}
