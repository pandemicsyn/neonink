import AppKit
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
        XCTAssertTrue(CLIInstallation.install(app: app, home: home).hasPrefix("Couldn’t install neonink."))
        XCTAssertEqual(try Data(contentsOf: link), Data("existing".utf8))
        try files.removeItem(at: link)
        for bundle in ["Neon Ink", "Neon Ink Dev"] {
            try files.createSymbolicLink(atPath: link.path, withDestinationPath: "/old/\(bundle).app/Contents/Helpers/neonink")
            XCTAssertEqual(CLIInstallation.install(app: app, home: home), "Installed at ~/.local/bin/neonink.")
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), helper.path)
            XCTAssertEqual(CLIInstallation.install(app: app, home: home), "Installed at ~/.local/bin/neonink.")
            try files.removeItem(at: link)
        }
        let unrelated = "/other/My Neon Ink Dev.app/Contents/Helpers/neonink"
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: unrelated)
        XCTAssertTrue(CLIInstallation.install(app: app, home: home).hasPrefix("Another link"))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), unrelated)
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

    func testStatusToneReflectsServerState() {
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
        // Pausing stops the listener, so this is the state the server really reports.
        XCTAssertEqual(
            AgentServicePresentation.statusTone(
                enabled: true,
                isRunning: false,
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
    }

    func testMenuBarKeepsTheDropAndPrioritizesServerStateOverUpdates() {
        typealias Menu = AgentServicePresentation.MenuBar
        let reminder = AvailableUpdateReminder(version: "1.0.0-beta.16", build: "1100.0.16")
        let running = Menu(status: .running, update: nil)
        XCTAssertEqual(running.icon, .drop)
        XCTAssertEqual(running.accessibilityTitle, "Neon Ink Agents")
        let available = Menu(status: .running, update: reminder)
        XCTAssertEqual(available.icon, .update)
        XCTAssertEqual(available.accessibilityTitle, "Neon Ink Agents, Update available (1.0 beta 16)")
        let unversioned = Menu(status: .running, update: AvailableUpdateReminder(version: "", build: ""))
        XCTAssertEqual(unversioned.accessibilityTitle, "Neon Ink Agents, Update available")

        for update in [nil, reminder] {
            let paused = Menu(status: .paused, update: update)
            XCTAssertEqual(paused.icon, .dimmed)
            XCTAssertTrue(paused.accessibilityTitle.contains("Paused"))
            let error = Menu(status: .error, update: update)
            XCTAssertEqual(error.icon, .warning)
            XCTAssertTrue(error.accessibilityTitle.contains("Server error"))
            XCTAssertEqual(error.accessibilityTitle.contains("Update available"), update != nil)
            XCTAssertEqual(Menu(status: .busy, update: update).icon, .drop)
            XCTAssertEqual(Menu(status: .inactive, update: update).icon, .dimmed)
        }
    }

    func testMenuBarMasksKeepTheSameFootprintAndDifferentiateTheBadges() throws {
        func mask(_ icon: AgentMenuBarIcon) throws -> NSBitmapImageRep {
            let image = icon.image
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        }
        func alpha(_ mask: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
            let color = try XCTUnwrap(mask.colorAt(
                x: Int(x * CGFloat(mask.pixelsWide) / 18), y: Int(y * CGFloat(mask.pixelsHigh) / 18)
            ))
            return color.alphaComponent
        }

        let drop = try mask(.drop)
        let paused = try mask(.dimmed)
        let update = try mask(.update)
        let warning = try mask(.warning)
        for icon in [drop, paused, update, warning] {
            XCTAssertGreaterThan(try alpha(icon, 9, 11), 0.45)
            XCTAssertEqual(try alpha(icon, 1, 1), 0)
        }
        XCTAssertLessThan(try alpha(paused, 9, 11), try alpha(drop, 9, 11))
        // The update dot is solid. The warning has an exclamation mark cut out of it.
        XCTAssertEqual(try alpha(drop, 14.5, 3.5), 0)
        XCTAssertGreaterThan(try alpha(update, 14.5, 3.5), 0.9)
        XCTAssertLessThan(try alpha(warning, 14.5, 3.5), 0.4)
        XCTAssertGreaterThan(try alpha(warning, 12.5, 3.5), 0.8)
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
        XCTAssertEqual(scope([:]).label, "No libraries shared")
        XCTAssertTrue(scope([:]).access.contains("can’t read any files yet"))
        let grants: [UUID: MCPGrantStatus] = [libA.id: .active(.readOnly), libB.id: .active(.readWrite)]
        XCTAssertEqual(scope(grants).label, "2 libraries shared")
        XCTAssertEqual(scope(grants).access, "Connected agents can read 2 libraries and edit files in 1 of them.")
        XCTAssertEqual(scope(grants, offline: [libB.id]).access, "Connected agents can read 1 library.")
        XCTAssertEqual(scope(grants, offline: [libA.id]).access, "Connected agents can read 1 library and edit files there.")
        XCTAssertEqual(scope(grants, offline: [libA.id]).label, "1 library shared")
        XCTAssertEqual(scope(grants, error: "unavailable").accessibleCount, 0)
        XCTAssertEqual(scope(grants, serving: false).accessibleCount, 0)
        XCTAssertNil(scope(grants, serving: false).label)
        XCTAssertEqual(scope(grants, serving: false).access, "Agents can’t access your libraries through Neon Ink.")
        XCTAssertEqual(scope(grants, offline: [libA.id, libB.id]).label, "No libraries available")
        XCTAssertEqual(scope([libA.id: .invalidatedRootMismatch(configuredLevel: .readOnly)]).accessibleCount, 0)
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(grantStatus: .active(.readOnly), isOffline: false,
                                                        storeErrorMessage: nil, serving: false),
            .init(label: "Read Only", tone: .neutral)
        )
        XCTAssertEqual(
            AgentServicePresentation.libraryStatusBadge(
                grantStatus: .inactiveRootUnavailable(configuredLevel: .readOnly), isOffline: false, storeErrorMessage: nil
            ),
            .init(label: "Offline", tone: .warning)
        )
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

    func testLibraryMenuDescribesAccessAsItIsNow() {
        func access(
            _ status: MCPGrantStatus, offline: Bool = false, error: String? = nil, enabled: Bool = true, paused: Bool = false, serving: Bool = true
        ) -> AgentServicePresentation.LibraryAccess {
            AgentServicePresentation.libraryAccess(
                grantStatus: status, isOffline: offline, storeErrorMessage: error, enabled: enabled, isPaused: paused, serving: serving
            )
        }
        XCTAssertEqual(access(.active(.readWrite)), .init(summary: "Agents · Read & Write", spoken: "Shared with agents, Read & Write"))
        XCTAssertEqual(access(.active(.readOnly)), .init(summary: "Agents · Read Only", spoken: "Shared with agents, Read Only"))
        for off in [access(.off), access(.off, offline: true), access(.off, enabled: false, serving: false), access(.active(.off))] {
            XCTAssertEqual(off, .init(summary: "Agent access off in Neon Ink", spoken: "Agent access off"))
        }
        // A saved permission must not sound active while agents can’t connect.
        XCTAssertEqual(access(.active(.readWrite), paused: true, serving: false).summary, "Agent access paused · Read & Write when you resume")
        XCTAssertEqual(access(.active(.readWrite), enabled: false, serving: false).summary, "Agent server off · Read & Write when you turn it on")
        XCTAssertEqual(access(.active(.readOnly), serving: false).summary, "Agent server not running · Read Only when it starts")
        XCTAssertFalse(access(.active(.readWrite), paused: true, serving: false).folderBlocked)
        XCTAssertFalse(access(.active(.readWrite), enabled: false, serving: false).folderBlocked)

        let unavailable = "Agent access paused · Folder unavailable"
        XCTAssertEqual(access(.inactiveRootUnavailable(configuredLevel: .readOnly)).summary, unavailable)
        XCTAssertTrue(access(.inactiveRootUnavailable(configuredLevel: .readOnly)).folderBlocked)
        for status in [MCPGrantStatus.active(.readOnly), .inactiveRootUnavailable(configuredLevel: .readOnly)] {
            XCTAssertEqual(access(status, offline: true).summary, unavailable)
        }
        // A different folder stays blocked however the server is doing.
        for (serving, offline) in [(true, false), (false, false), (true, true)] {
            let replaced = access(.invalidatedRootMismatch(configuredLevel: .readWrite), offline: offline, serving: serving)
            XCTAssertEqual(replaced.summary, "Agent access is blocked because this folder was replaced")
            XCTAssertEqual(replaced.spoken, replaced.summary)
            XCTAssertTrue(replaced.folderBlocked)
        }
        XCTAssertEqual(access(.off, error: "Corrupt grant store").summary, "Agent access blocked · Check Settings → Agents")
    }

    func testSavedAccessFolderAndResearchNotesDescribeSeparateStates() {
        typealias UI = AgentServicePresentation
        XCTAssertNil(UI.savedAccessHeading(enabled: true, isPaused: false, serving: true))
        XCTAssertEqual(UI.savedAccessHeading(enabled: false, isPaused: false, serving: false), "When you turn on the server")
        XCTAssertEqual(UI.savedAccessHeading(enabled: true, isPaused: true, serving: false), "When you resume the server")
        XCTAssertEqual(UI.savedAccessHeading(enabled: true, isPaused: false, serving: false), "When the server is running")

        XCTAssertNil(UI.folderNote(grantStatus: .active(.readOnly), isOffline: false, storeErrorMessage: nil))
        XCTAssertNil(UI.folderNote(grantStatus: .active(.readOnly), isOffline: true, storeErrorMessage: "unreadable"))
        for status in [MCPGrantStatus.active(.readOnly), .inactiveRootUnavailable(configuredLevel: .readOnly)] {
            let note = UI.folderNote(grantStatus: status, isOffline: true, storeErrorMessage: nil)
            XCTAssertTrue(note?.contains("Read Only access resumes if the same folder returns") == true)
        }
        XCTAssertEqual(UI.folderNote(grantStatus: .off, isOffline: true, storeErrorMessage: nil), "The folder is offline. Agent access is off.")
        let replaced = UI.folderNote(
            grantStatus: .invalidatedRootMismatch(configuredLevel: .readWrite), isOffline: true, storeErrorMessage: nil
        )
        XCTAssertTrue(replaced?.hasPrefix("Agent access is blocked because this folder was replaced.") == true)
        XCTAssertFalse(replaced?.contains("resumes") == true)
    }

    func testAppListOffersOneCodexSetupWithAChoiceOfHandoffs() {
        XCTAssertEqual(AgentApp.allCases.map(\.name), ["Codex", "Claude Desktop", "Claude Code", "Cursor", "Grok Bot", "Other MCP app"])
        XCTAssertEqual(AgentSetupMethod.choices(for: .codex, codexInstalled: true), [.plugin, .prompt, .terminal, .manual])
        XCTAssertEqual(AgentSetupMethod.choices(for: .codex, codexInstalled: false), [.prompt, .terminal, .manual])
        for app in AgentApp.allCases {
            XCTAssertNotNil(app.iconURL, app.name)
            for method in AgentSetupMethod.choices(for: app, codexInstalled: true) {
                let text = method.payload(for: app, port: 8591, helper: "/Applications/Neon Ink.app/Contents/Helpers/neonink")
                XCTAssertFalse(text.contains("pbpaste"))
                XCTAssertEqual(text.contains("••••••••"), !method.needsSignIn, method.rawValue)
                XCTAssertFalse(text.contains("${"), method.rawValue)
                if !method.needsSignIn {
                    XCTAssertEqual(method.action, "Copy Configuration")
                }
                if method == .terminal { XCTAssertFalse(text.contains("\n")) }
            }
        }
        for client in MCPClientConfiguration.allCases {
            XCTAssertFalse(AgentServicePresentation.setupStep(for: client).isEmpty)
        }
        let generic = AgentServicePresentation.setupStep(for: .generic)
        XCTAssertTrue(generic.contains("includes your token"))
        XCTAssertFalse(generic.contains(MCPClientConfiguration.tokenEnvironmentVariable))
        let claude = AgentServicePresentation.setupStep(for: .claudeCode)
        XCTAssertTrue(claude.contains("includes your token"))
        XCTAssertTrue(claude.contains("mcpServers in your personal ~/.claude.json"))
        XCTAssertTrue(claude.contains("Keep it out of the project’s .mcp.json"))
    }

    func testGrokBotUsesSeparateCommandAndArgumentsForThisComputer() {
        let helper = "/Applications/Neon Ink.app/Contents/Helpers/neonink"
        let method = AgentSetupMethod.customConnector
        XCTAssertEqual(AgentSetupMethod.choices(for: .grokBot, codexInstalled: false), [method])
        XCTAssertEqual(AgentApp.grokBot.configuration, .stdio)
        XCTAssertEqual(method.action, "Copy Command")
        XCTAssertEqual(method.payload(for: .grokBot, port: 8173, helper: helper), helper)
        XCTAssertEqual(GrokBotConnector(port: MCPServerConfiguration.defaultPort).arguments, ["mcp"])
        XCTAssertEqual(GrokBotConnector(port: 8173).arguments, ["mcp", "--port", "8173"])
    }

    func testClaudeCommandQuotesTheHelperAndForwardsOnlyThePort() throws {
        let helper = "/Applications/Sam's $HOME/Neon Ink.app/Contents/Helpers/neonink"
        let command = AgentSetupMethod.terminal.payload(for: .claudeCode, port: 8591, helper: helper)
        XCTAssertEqual(AgentSetupMethod.choices(for: .claudeCode, codexInstalled: false), [.terminal, .replace, .manual])
        let replacement = AgentSetupMethod.replace.payload(for: .claudeCode, port: 8591, helper: helper)
        XCTAssertEqual(replacement, "claude mcp remove --scope local neonink && " + command)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-f", "-c", "claude() { printf '%s\\n' \"$@\"; }\n" + command]
        process.standardOutput = output
        try process.run()
        let reply = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: reply, as: UTF8.self).components(separatedBy: "\n"),
                       ["mcp", "add", "--scope", "local", "neonink", "--env", "NEON_INK_MCP_PORT=8591", "--", helper, "mcp", ""])
    }

    func testConnectionResultDatesTheRequestAndQualifiesTheReportedName() throws {
        typealias UI = AgentServicePresentation
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let calendar = Calendar.current
        XCTAssertTrue(UI.connectionTitle(at: now, now: now, calendar: calendar).hasPrefix("A client connected at "))
        // An older result shows its date so it can’t pass for today’s.
        let earlier = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        XCTAssertTrue(UI.connectionTitle(at: earlier, now: now, calendar: calendar).hasPrefix("A client connected on "))

        XCTAssertEqual(
            UI.connectionIdentity(reportedName: "codex-mcp-client"),
            "It called itself “codex-mcp-client”. Any app with the token can use this name."
        )
        XCTAssertTrue(UI.connectionIdentity(reportedName: nil).contains("didn’t give a name"))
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

        let fixedDate = Date(timeIntervalSince1970: 50096) // 13:54:56 UTC
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(AgentActivityFormatting.timestampText(fixedDate, timeZone: utc), "13:54:56")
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
        XCTAssertEqual(NeonInkSettingsTab.allCases, [.reading, .appearance, .privacy, .agents, .research, .suggestions, .usage])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("autocomplete") }, [.suggestions])
        XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches("Exa budget") }, [.research])
        XCTAssertEqual(NeonInkSettingsTab.privacy.title, "Privacy")
        for alias in ["General", "icon", "app icon", "themes"] {
            XCTAssertEqual(NeonInkSettingsTab.fromLaunchArgument(alias), .appearance)
        }
        for alias in ["Privacy & Reports", "reports", "HTML"] {
            XCTAssertEqual(NeonInkSettingsTab.fromLaunchArgument(alias), .privacy)
        }
        for query in ["Codex", "Command Line", "Launch at Login", "Activity", "Grok Bot", "Grokbot", "custom connector", "This computer"] {
            XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches(query) }, [.agents], query)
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
        let gate = CleanupGate()
        defer { gate.open() }
        var cleanupFinished = false
        var finishedAtReply: [Bool] = []
        let entered = expectation(description: "cleanup started")
        let replied = expectation(description: "replied after cleanup")
        let repliedAgain = expectation(description: "no second reply")
        repliedAgain.isInverted = true

        // The timeout is far beyond every wait below, so only cleanup can cause the reply.
        let started = coordinator.beginBoundedTermination(
            timeout: .seconds(60),
            cleanup: {
                entered.fulfill()
                await gate.wait()
                cleanupFinished = true
            },
            reply: {
                finishedAtReply.append(cleanupFinished)
                (finishedAtReply.count == 1 ? replied : repliedAgain).fulfill()
            }
        )

        XCTAssertTrue(started)
        XCTAssertFalse(
            coordinator.beginBoundedTermination(
                timeout: .seconds(60),
                cleanup: { XCTFail("A second termination must not start cleanup") },
                reply: { XCTFail("A second termination must not reply") }
            )
        )

        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(finishedAtReply, [], "Quit replied while cleanup was still running")
        XCTAssertFalse(coordinator.hasRepliedToTermination)

        gate.open()
        await fulfillment(of: [replied], timeout: 5)
        await fulfillment(of: [repliedAgain], timeout: 0.1)
        XCTAssertEqual(finishedAtReply, [true], "The one reply must follow completed cleanup")
        XCTAssertTrue(coordinator.hasRepliedToTermination)
    }

    func testBoundedTerminationRepliesOnceOnTimeoutEvenWhenCleanupIgnoresCancellation() async {
        let coordinator = AppSceneCoordinator()
        let gate = CleanupGate()
        defer { gate.open() }
        var cleanupFinished = false
        var cleanupWasCancelled = false
        var finishedAtReply: [Bool] = []
        let entered = expectation(description: "cleanup started")
        let replied = expectation(description: "replied on timeout")
        let completed = expectation(description: "cleanup finished after the reply")
        let repliedAgain = expectation(description: "no second reply")
        repliedAgain.isInverted = true

        // Cleanup stays suspended until the test opens the gate, so only the timeout can reply.
        let timeout = Duration.milliseconds(60)
        let start = ContinuousClock.now
        let started = coordinator.beginBoundedTermination(
            timeout: timeout,
            cleanup: {
                entered.fulfill()
                await gate.wait()
                cleanupWasCancelled = Task.isCancelled
                cleanupFinished = true
                completed.fulfill()
            },
            reply: {
                XCTAssertGreaterThanOrEqual(start.duration(to: .now), timeout)
                finishedAtReply.append(cleanupFinished)
                (finishedAtReply.count == 1 ? replied : repliedAgain).fulfill()
            }
        )

        XCTAssertTrue(started)
        // Leave scheduling headroom while catching a fallback to the three-second default.
        await fulfillment(of: [entered, replied], timeout: 1)
        XCTAssertEqual(finishedAtReply, [false], "The timeout must reply while cleanup is still suspended")
        XCTAssertFalse(cleanupFinished)

        gate.open()
        await fulfillment(of: [completed], timeout: 5)
        await fulfillment(of: [repliedAgain], timeout: 0.1)
        XCTAssertTrue(cleanupWasCancelled)
        XCTAssertEqual(finishedAtReply, [false], "Late cleanup must not reply again")
    }
}

/// Suspends cleanup without observing cancellation. Opening it more than once is safe, so a
/// failed test can always release the suspended task.
@MainActor
private final class CleanupGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}
