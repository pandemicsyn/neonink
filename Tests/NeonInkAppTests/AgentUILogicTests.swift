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
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "/old/Neon Ink.app/Contents/Helpers/neonink")
        for _ in 0..<2 {
            XCTAssertEqual(CLIInstallation.install(app: app, home: home), "Installed at ~/.local/bin/neonink.")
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
        XCTAssertFalse(one.contains("right now"))
        let off = notice(["Notes"], serving: false)
        let limited = notice(["Notes"], limit: true, serving: false)
        let offline = notice([], disconnected: 1)
        // When agents can’t spend yet, say so before describing the saved choice.
        for message in [off, limited, offline] {
            XCTAssertTrue(message.hasPrefix("Agents can’t spend Exa credits right now."))
            XCTAssertTrue(message.contains("When access resumes, any connected agent can spend your credits"))
            XCTAssertTrue(message.contains("even with Read Only access"))
        }
        XCTAssertTrue(off.contains("The server isn’t running. Permission is saved for Notes."))
        XCTAssertTrue(limited.contains("exceed this month’s limit"))
        XCTAssertFalse(limited.contains("server"))
        XCTAssertTrue(offline.contains("Permission is saved for 1 offline library."))
        let mixed = notice(["Notes"], disconnected: 2)
        XCTAssertTrue(mixed.hasPrefix("Exa spending is on for Notes and 2 offline libraries."))
        for message in [offline, mixed] {
            XCTAssertTrue(message.contains("same folder comes back online"))
            XCTAssertTrue(message.contains("Reconnect Folder turns off agent access and spending"))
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
                   offline: Set<UUID> = [], error: String? = nil, spending: Int = 0) -> AgentServicePresentation.SharingScope {
            AgentServicePresentation.sharingScope(
                libraries: [libA, libB], grantStatuses: statuses, offlineLibraryIDs: offline,
                storeErrorMessage: error, serving: serving, spendingCount: spending
            )
        }
        XCTAssertEqual(scope([:]).label, "No libraries shared")
        XCTAssertTrue(scope([:]).detail.contains("can’t read any files yet"))
        let grants: [UUID: MCPGrantStatus] = [libA.id: .active(.readOnly), libB.id: .active(.readWrite)]
        XCTAssertEqual(scope(grants).label, "2 libraries shared")
        XCTAssertEqual(scope(grants).detail, "Connected agents can’t spend Exa credits. Pause stops all clients and keeps your permissions.")
        XCTAssertTrue(scope(grants, spending: 1).detail.hasPrefix("Connected agents can spend Exa credits in 1 library."))
        XCTAssertEqual(scope(grants).access, "Connected agents can read 2 libraries and edit files in 1 of them.")
        XCTAssertEqual(scope(grants, offline: [libB.id]).access, "Connected agents can read 1 library.")
        XCTAssertEqual(scope(grants, offline: [libA.id]).access, "Connected agents can read 1 library and edit files there.")
        XCTAssertEqual(scope(grants, offline: [libA.id]).label, "1 library shared")
        XCTAssertEqual(scope(grants, error: "unavailable").accessibleCount, 0)
        XCTAssertEqual(scope(grants, serving: false).accessibleCount, 0)
        // A saved spending choice never makes a stopped server look available.
        XCTAssertNil(scope(grants, serving: false, spending: 2).label)
        XCTAssertEqual(scope(grants, serving: false, spending: 2).detail, "Agents can’t read your files or spend credits through Neon Ink.")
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

        func research(offline: Bool = false, limit: Bool = false, serving: Bool) -> String {
            UI.researchNote(folderUnavailable: offline, limitReached: limit, serving: serving)
        }
        XCTAssertTrue(research(serving: true).hasPrefix("Agents can send note text to Exa and use your credits"))
        XCTAssertTrue(research(serving: false).hasPrefix("Once the server is running"))
        for serving in [true, false] {
            XCTAssertTrue(research(limit: true, serving: serving).contains("this month’s limit"))
            XCTAssertTrue(research(offline: true, limit: true, serving: serving).contains("while the folder is offline"))
        }
    }

    func testEachClientHasItsOwnTokenPathAndCommandsNeverHoldTheToken() {
        typealias UI = AgentServicePresentation
        let helper = "/Applications/Sam’s 'Best' Apps/Neon Ink.app/Contents/Helpers/neonink"
        let export = "export NEON_INK_MCP_TOKEN=\"$(pbpaste)\""
        let signIn = "pbpaste | NEON_INK_MCP_PORT=8591 '/Applications/Sam’s '\\''Best'\\'' Apps/Neon Ink.app/Contents/Helpers/neonink' auth login"
        for client in MCPClientConfiguration.allCases {
            let delivery = UI.tokenDelivery(for: client, port: 8591, helper: helper)
            switch client {
            case .codex, .claudeCode: XCTAssertEqual(delivery, .terminal(command: export))
            case .codexApp, .cursor, .stdio: XCTAssertEqual(delivery, .signIn(command: signIn))
            case .generic: XCTAssertEqual(delivery, .environment)
            }
            // A trailing line break would run the command as soon as it’s pasted, before the token is copied.
            XCTAssertFalse(delivery.command?.contains("\n") == true)
            XCTAssertFalse(UI.setupSummary(for: client).isEmpty)
            XCTAssertFalse(UI.setupStep(for: client).isEmpty)
            let recovery = UI.tokenRecovery(for: client)
            switch delivery {
            case .terminal: XCTAssertTrue(recovery.contains("repeat steps 2 and 3 in that Terminal window"))
            case .signIn:
                XCTAssertTrue(recovery.contains("Repeat steps 2 and 3"))
                XCTAssertTrue(recovery.contains("overrides the saved token"))
            case .environment: XCTAssertTrue(recovery.contains("Copy the current token, update NEON_INK_MCP_TOKEN"))
            }
        }
        XCTAssertTrue(UI.setupSummary(for: .codex).contains("Terminal"))
        XCTAssertTrue(UI.setupSummary(for: .codexApp).contains("Keychain"))
        XCTAssertTrue(UI.tokenStep(for: .codex).contains("same Terminal window"))
        XCTAssertTrue(UI.tokenStep(for: .codexApp).contains("quit and reopen the Codex app"))
        let generic = UI.setupStep(for: .generic)
        for term in [MCPClientConfiguration.tokenEnvironmentVariable, "Authorization", "Bearer"] {
            XCTAssertTrue(generic.contains(term))
        }
    }

    func testSignInCommandReachesAHelperWithSpacesAndQuotesInItsPath() throws {
        // Run the generated line in a shell with a stand-in for the clipboard and helper.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Sam's \(UUID().uuidString) $HOME")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let helper = folder.appendingPathComponent("neonink")
        try Data("#!/bin/sh\necho \"$NEON_INK_MCP_PORT $* $(cat)\"\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let command = try XCTUnwrap(AgentServicePresentation.tokenDelivery(for: .codexApp, port: 8591, helper: helper.path).command)

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-f", "-c", "pbpaste() { printf example; }\n" + command]
        process.standardOutput = output
        try process.run()
        let reply = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "8591 auth login example\n")
    }

    func testConnectionResultKeepsTheReportedNameItsLimitsAndTheNextStepTogether() throws {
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
        XCTAssertTrue(UI.connectionNextStep(for: .codex, reportedName: "codex", accessibleCount: 0).contains("empty list"))
        XCTAssertTrue(UI.connectionNextStep(for: .codex, reportedName: "codex", accessibleCount: 1).contains("Compare the names"))
        // The sign-in’s own request doesn’t mean the app has connected.
        let names: [MCPClientConfiguration: String] = [
            .codex: "Codex", .codexApp: "the Codex app", .claudeCode: "Claude Code",
            .cursor: "Cursor", .stdio: "your app", .generic: "your app"
        ]
        for client in MCPClientConfiguration.allCases {
            let next = UI.connectionNextStep(for: client, reportedName: "neonink-cli", accessibleCount: 1)
            let name = try XCTUnwrap(names[client])
            XCTAssertTrue(next.contains("The sign-in command uses this name"))
            XCTAssertTrue(next.contains("restart \(name) to see its request"))
        }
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
        for query in ["Codex", "Command Line", "Launch at Login", "Activity"] {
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
