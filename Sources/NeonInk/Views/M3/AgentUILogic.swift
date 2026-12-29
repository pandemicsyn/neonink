import Foundation
import NeonInkCore
import NeonInkMCP
import Observation

enum NeonInkSceneID {
    static let mainWindow = "neonink-main"
}

enum NeonInkSettingsTab: String, CaseIterable, Hashable, Sendable {
    case reading
    case appearance
    case privacy
    case agents
    case research
    case suggestions
    case usage

    var title: String {
        switch self {
        case .usage: "Usage"
        case .reading: "Reading"
        case .appearance: "Appearance"
        case .privacy: "Privacy"
        case .research: "Research"
        case .suggestions: "Writing"
        case .agents: "Agents"
        }
    }

    var systemImage: String {
        switch self {
        case .usage: "chart.bar"
        case .reading: "book"
        case .appearance: "paintpalette"
        case .privacy: "hand.raised"
        case .research: "globe"
        case .suggestions: "pencil"
        case .agents: "dot.radiowaves.left.and.right"
        }
    }

    private var keywords: String {
        switch self {
        case .usage: "spending costs tokens history statistics"
        case .reading: "font typography typeface text size line spacing measure column width"
        case .appearance: "General Dock app icon themes light dark system colors palette import export landscape background empty reader motion speed light animated still plain aurora"
        case .privacy: "Sentry share diagnostics crashes errors render timings JavaScript HTML files reports previews scripts"
        case .research: "Exa key web search Collect credits spending budget monthly limit libraries"
        case .suggestions: "suggestions write by voice OpenRouter key AI model autocomplete complete type ahead writing Tab libraries edit by voice dictation prompt"
        case .agents: "Codex Claude Code Cursor Desktop extension MCP server URL token replace port connect app access permissions libraries sharing exclusions reset Command Line Launch at Login Activity"
        }
    }

    func matches(_ query: String) -> Bool {
        let terms = "\(title) \(keywords)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { terms.localizedStandardContains(String($0)) }
    }

    static func fromLaunchArgument(_ value: String) -> Self? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "usage": .usage
        case "reading", "typography": .reading
        case "appearance", "themes", "general", "icon", "app icon": .appearance
        case "privacy", "html", "reports", "privacy & reports": .privacy
        case "research", "exa": .research
        case "writing", "suggestions", "openrouter": .suggestions
        case "agents", "agent", "mcp": .agents
        default: nil
        }
    }
}

enum AgentPortValidationResult: Equatable, Sendable {
    case valid(Int)
    case empty
    case invalidFormat
    case outOfRange(Int)

    var validPort: Int? {
        if case .valid(let port) = self {
            return port
        }
        return nil
    }
}

enum AgentServerPortValidator {
    static let validRange = 1024...65535

    static func validate(_ rawInput: String) -> AgentPortValidationResult {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }
        guard trimmed.allSatisfy(\.isASCII),
              let parsed = Int(trimmed) else {
            return .invalidFormat
        }
        guard validRange.contains(parsed) else {
            return .outOfRange(parsed)
        }
        return .valid(parsed)
    }

    static func canApply(draft: String, currentPort: Int, isBusy: Bool) -> Bool {
        guard !isBusy, let validPort = validate(draft).validPort else {
            return false
        }
        return validPort != currentPort
    }

    static func helperMessage(for result: AgentPortValidationResult) -> String? {
        switch result {
        case .valid:
            return nil
        case .empty:
            return "Enter a port between \(validRange.lowerBound) and \(validRange.upperBound)."
        case .invalidFormat:
            return "Port must be a whole number between \(validRange.lowerBound) and \(validRange.upperBound)."
        case .outOfRange:
            return "Choose a port between \(validRange.lowerBound) and \(validRange.upperBound)."
        }
    }
}

enum AgentServicePresentation {
    enum StatusTone: Equatable, Sendable {
        case inactive
        case running
        case paused
        case busy
        case error
    }

    enum LibraryBadgeTone: Equatable, Sendable {
        case neutral
        case active
        case warning
    }

    struct LibraryBadge: Equatable, Sendable {
        let label: String
        let tone: LibraryBadgeTone
    }

    /// Describes the reader's existing Exa choice before another agent connects.
    static func spendingNotice(
        libraryNames: [String], disconnected: Int, settingsUnreadable: Bool, limitReached: Bool, serving: Bool
    ) -> String {
        if settingsUnreadable {
            return "Neon Ink can’t read your research settings, so agents can’t use Exa. Check Settings → Research."
        }
        var places: [String] = []
        if let first = libraryNames.first {
            places.append(libraryNames.count == 1 ? first : "\(libraryNames.count) shared libraries")
        }
        if disconnected > 0 {
            places.append(disconnected == 1 ? "1 offline library" : "\(disconnected) offline libraries")
        }
        guard !places.isEmpty else {
            return "Agents can’t spend Exa credits. You can allow this for each shared library in Settings → Research."
        }
        let place = places.joined(separator: " and ")
        var text: String
        if libraryNames.isEmpty || limitReached || !serving {
            // Say what's possible now before describing the saved choice.
            text = "Agents can’t spend Exa credits right now."
            if limitReached {
                text += " Searches are paused because they would exceed this month’s limit."
            } else if !serving {
                text += " The server isn’t running."
            }
            text += " Permission is saved for \(place). When access resumes, any connected agent can"
        } else {
            text = "Exa spending is on for \(place). Any connected agent can"
        }
        text += " spend your credits and send note text to Exa without asking, even with Read Only access. Change this in Settings → Research."
        if disconnected > 0 {
            text += " Access resumes if the same folder comes back online at the same location. Choosing Reconnect Folder turns off agent access and spending for that library."
        }
        return text
    }

    static func statusTone(
        enabled: Bool,
        isRunning: Bool,
        isPaused: Bool,
        isBusy: Bool,
        errorMessage: String?
    ) -> StatusTone {
        if isBusy {
            return .busy
        }
        if let errorMessage, !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .error
        }
        guard enabled else {
            return .inactive
        }
        if isPaused {
            return .paused
        }
        return isRunning ? .running : .inactive
    }

    static func menuBarSymbolName(
        enabled: Bool,
        isRunning: Bool,
        isPaused: Bool,
        isBusy: Bool,
        errorMessage: String?
    ) -> String {
        switch statusTone(
            enabled: enabled,
            isRunning: isRunning,
            isPaused: isPaused,
            isBusy: isBusy,
            errorMessage: errorMessage
        ) {
        case .error:
            return "exclamationmark.triangle"
        case .paused:
            return "pause.circle"
        case .running:
            return "dot.radiowaves.left.and.right"
        case .busy, .inactive:
            return "ellipsis.circle"
        }
    }

    static func menuBarStatusSummary(
        statusText: String,
        activeSubscriptions: Int
    ) -> String {
        let trimmed = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "MCP Server" : trimmed
        guard activeSubscriptions > 0 else {
            return base
        }
        return "\(base) · \(subscriptionsLabel(count: activeSubscriptions))"
    }

    static func subscriptionsLabel(count: Int) -> String {
        let clamped = max(0, count)
        return clamped == 1 ? "1 active subscription" : "\(clamped) active subscriptions"
    }

    static func reviewInboxMenuTitle(pendingCount: Int) -> String {
        let clamped = max(0, pendingCount)
        return clamped > 0 ? "Inbox (\(clamped))" : "Inbox"
    }

    struct SharingScope: Equatable {
        let accessibleCount: Int
        /// Nil while the server is off or permissions can’t be read. The detail explains why.
        let label: String?
        /// What agents can do now, for the header.
        let detail: String
        /// File access on its own, for the connection result.
        let access: String
    }

    static func sharingScope(
        libraries: [LibraryRecord],
        grantStatuses: [UUID: MCPGrantStatus],
        offlineLibraryIDs: Set<UUID>,
        storeErrorMessage: String?,
        serving: Bool,
        spendingCount: Int = 0
    ) -> SharingScope {
        func unavailable(_ detail: String, label: String? = nil) -> SharingScope {
            SharingScope(accessibleCount: 0, label: label, detail: detail, access: detail)
        }
        guard storeErrorMessage == nil else {
            return unavailable("Library access is blocked until sharing settings are repaired.")
        }
        guard serving else {
            return unavailable("Agents can’t read your files or spend credits through Neon Ink.")
        }
        let levels = libraries.filter { !offlineLibraryIDs.contains($0.id) }
            .map { (grantStatuses[$0.id] ?? .off).effectiveLevel }.filter { $0 != .off }
        guard !levels.isEmpty else {
            let hasSavedAccess = libraries.contains { (grantStatuses[$0.id] ?? .off).configuredLevel != .off }
            return hasSavedAccess
                ? unavailable("Connected agents can’t read any files right now. Check the folders under Library access.", label: "No libraries available")
                : unavailable("Connected agents can’t read any files yet. Share a library when you’re ready.", label: "No libraries shared")
        }
        let count = levels.count
        let writable = levels.filter(\.allowsWrite).count
        let access = "Connected agents can read \(count == 1 ? "1 library" : "\(count) libraries")"
            + (writable == 0 ? "." : writable == count ? " and edit files there." : " and edit files in \(writable) of them.")
        let spending = spendingCount == 0
            ? "Connected agents can’t spend Exa credits."
            : "Connected agents can spend Exa credits in \(spendingCount == 1 ? "1 library" : "\(spendingCount) libraries")."
        return SharingScope(
            accessibleCount: count, label: count == 1 ? "1 library shared" : "\(count) libraries shared",
            detail: "\(spending) Pause stops all clients and keeps your permissions.", access: access
        )
    }

    /// Separates saved permissions from current access. Nil while the server is running.
    static func savedAccessHeading(enabled: Bool, isPaused: Bool, serving: Bool) -> String? {
        if serving { return nil }
        if !enabled { return "When you turn on the server" }
        return isPaused ? "When you resume the server" : "When the server is running"
    }

    private static let replacedFolder = "Agent access is blocked because this folder was replaced"

    /// What a library’s menu and VoiceOver say about agent access.
    struct LibraryAccess: Equatable {
        let summary: String
        let spoken: String
        /// The saved folder is missing or replaced, so the menu offers to reconnect it.
        var folderBlocked = false
    }

    /// Describes access as it is now. A saved permission isn’t in effect while the server is off or paused.
    static func libraryAccess(
        grantStatus: MCPGrantStatus, isOffline: Bool, storeErrorMessage: String?, enabled: Bool, isPaused: Bool, serving: Bool
    ) -> LibraryAccess {
        func access(_ state: String, _ detail: String, folderBlocked: Bool = false) -> LibraryAccess {
            LibraryAccess(summary: "\(state) · \(detail)", spoken: "\(state), \(detail)", folderBlocked: folderBlocked)
        }
        // This affects every library, so Settings explains it once.
        guard storeErrorMessage == nil else { return access("Agent access blocked", "Check Settings → Agents") }
        if case .invalidatedRootMismatch = grantStatus {
            return LibraryAccess(summary: replacedFolder, spoken: replacedFolder, folderBlocked: true)
        }
        let level = grantStatus.configuredLevel
        guard level != .off else {
            return LibraryAccess(summary: "Agent access off in Neon Ink", spoken: "Agent access off")
        }
        if isOffline || grantStatus.isBlocked {
            return access("Agent access paused", "Folder unavailable", folderBlocked: true)
        }
        guard !serving else {
            return LibraryAccess(summary: "Agents · \(level.displayName)", spoken: "Shared with agents, \(level.displayName)")
        }
        if !enabled { return access("Agent server off", "\(level.displayName) when you turn it on") }
        return isPaused
            ? access("Agent access paused", "\(level.displayName) when you resume")
            : access("Agent server not running", "\(level.displayName) when it starts")
    }

    /// Explains a folder problem separately from the saved permission.
    static func folderNote(grantStatus: MCPGrantStatus, isOffline: Bool, storeErrorMessage: String?) -> String? {
        guard storeErrorMessage == nil else { return nil }
        if case .invalidatedRootMismatch = grantStatus {
            return "\(replacedFolder). Reconnect the original folder or turn off its saved access."
        }
        guard isOffline || grantStatus.isBlocked else { return nil }
        let level = grantStatus.configuredLevel
        guard level != .off else { return "The folder is offline. Agent access is off." }
        return "The folder is offline, so agents can’t use it. \(level.displayName) access resumes if the same folder returns to this location. Choosing Reconnect Folder turns it off."
    }

    /// Shown only beside a library whose saved permission lets agents spend credits.
    static func researchNote(folderUnavailable: Bool, limitReached: Bool, serving: Bool) -> String {
        if folderUnavailable {
            return "Agents can’t use Exa while the folder is offline. Your permission to spend credits is saved."
        }
        if limitReached {
            return "Exa searches are paused because they would exceed this month’s limit. Your permission to spend credits is saved."
        }
        return serving
            ? "Agents can send note text to Exa and use your credits without asking."
            : "Once the server is running, agents can send note text to Exa and use your credits without asking."
    }

    // MARK: - Connecting an app

    /// How each app gets the shared token. Commands read the clipboard and never contain the token.
    enum TokenDelivery: Equatable, Sendable {
        /// Sets a variable for one Terminal window.
        case terminal(command: String)
        /// Saves the token in Keychain for the bundled helper.
        case signIn(command: String)
        /// The app reads a variable that the person sets up.
        case environment

        var command: String? {
            switch self {
            case .terminal(let command), .signIn(let command): command
            case .environment: nil
            }
        }
    }

    static func signInCommand(port: Int, helper: String) -> String {
        "pbpaste | NEON_INK_MCP_PORT=\(port) \(helper) auth login"
    }

    static func tokenDelivery(for client: MCPClientConfiguration, port: Int, helper: String) -> TokenDelivery {
        switch client {
        case .codex, .claudeCode:
            .terminal(command: "export \(MCPClientConfiguration.tokenEnvironmentVariable)=\"$(pbpaste)\"")
        case .codexApp, .cursor, .stdio:
            .signIn(command: signInCommand(port: port, helper: "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"))
        case .generic:
            .environment
        }
    }

    /// The name to use in a sentence about opening or restarting the client.
    static func appName(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex: "Codex"
        case .codexApp: "the Codex app"
        case .claudeCode, .cursor: client.title
        case .stdio, .generic: "your app"
        }
    }

    /// Says what a choice involves before anyone copies anything.
    static func setupSummary(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex: "Use this when you start Codex from Terminal. You’ll supply the token in that window."
        case .codexApp: "Use this for the Codex app on your Mac. You’ll sign in once and save the token in Keychain."
        case .claudeCode: "Use this when you start Claude Code from Terminal. You’ll supply the token in that window."
        case .cursor: "You’ll sign in once and save the token in Keychain."
        case .stdio: "For apps that start a local command. You’ll sign in once and save the token in Keychain."
        case .generic: "For apps that support MCP \(MCPServerConfiguration.protocolVersion) over HTTP."
        }
    }

    static func setupStep(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex, .codexApp: "Add the example to ~/.codex/config.toml. Keep your other servers. If neonink is already there, replace only that entry."
        case .claudeCode: "Add neonink under mcpServers in .mcp.json at the root of your trusted project. Keep your other servers."
        case .cursor: "Add neonink under mcpServers in .cursor/mcp.json in your trusted project. Keep your other servers."
        case .stdio: "Add neonink to your app’s MCP settings and adapt the variable syntax."
        case .generic: "Use the example in your app’s MCP settings. Adapt the variable syntax to send NEON_INK_MCP_TOKEN as a Bearer token in the Authorization header."
        }
    }

    /// What to do once the token is on the clipboard.
    static func tokenStep(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex, .claudeCode:
            "Then start \(appName(for: client)) in the same Terminal window."
        case .codexApp, .cursor, .stdio:
            "Look for “saved_token” in the reply, then quit and reopen \(appName(for: client))."
        case .generic:
            "Set NEON_INK_MCP_TOKEN in the environment that launches the app, then quit and reopen it. Apps opened from the Dock may miss shell variables."
        }
    }

    /// Repeating both steps works even if the clipboard changed or expired.
    static func tokenRecovery(for client: MCPClientConfiguration) -> String {
        let problem = "A request had a missing or invalid token."
        switch client {
        case .codex, .claudeCode:
            return "\(problem) Quit \(appName(for: client)), repeat steps 2 and 3 in that Terminal window, then start it again."
        case .codexApp, .cursor, .stdio:
            return "\(problem) Repeat steps 2 and 3, then quit and reopen \(appName(for: client)). If you set NEON_INK_MCP_TOKEN for it, update or remove that variable. It overrides the saved token."
        case .generic:
            return "\(problem) Copy the current token, update NEON_INK_MCP_TOKEN, then quit and reopen your app."
        }
    }

    static func connectionTitle(at date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        guard !calendar.isDate(date, inSameDayAs: now) else { return "A client connected at \(time)" }
        return "A client connected on \(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }

    /// The name comes from the client, so never present it as proof of who connected.
    static func connectionIdentity(reportedName: String?) -> String {
        guard let reportedName, !reportedName.isEmpty else {
            return "It didn’t give a name. Any app with the token can connect."
        }
        return "It called itself “\(reportedName)”. Any app with the token can use this name."
    }

    static func connectionNextStep(for client: MCPClientConfiguration, reportedName: String?, accessibleCount: Int) -> String {
        // Signing in makes its own request, which says nothing about the app yet.
        if reportedName == "neonink-cli" {
            return "The sign-in command uses this name. Choose Check Again, then restart \(appName(for: client)) to see its request."
        }
        return accessibleCount == 0
            ? "Ask the agent to run list_libraries. Expect an empty list for now."
            : "Ask the agent to run list_libraries. Compare the names and permissions with Library access."
    }

    static func libraryStatusBadge(
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?,
        serving: Bool = true
    ) -> LibraryBadge {
        if storeErrorMessage != nil {
            return LibraryBadge(label: "Blocked", tone: .warning)
        }
        if case .invalidatedRootMismatch = grantStatus {
            return LibraryBadge(label: "Blocked", tone: .warning)
        }
        if isOffline || grantStatus.isBlocked {
            return LibraryBadge(label: "Offline", tone: .warning)
        }
        let level = grantStatus.effectiveLevel
        return LibraryBadge(
            label: level.displayName,
            tone: level == .off || !serving ? .neutral : .active
        )
    }
}

enum AgentActivityFormatting {
    static func resultLabel(_ outcome: MCPToolOutcome?, status: Int) -> String {
        switch outcome {
        case .previewed: "Preview"
        case .saved: "Saved"
        case .requested: "Requested"
        case .alreadyRequested: "Duplicate"
        case .failed: "Tool error"
        case nil: "HTTP \(status)"
        }
    }

    enum HTTPStatusCategory: Equatable, Sendable {
        case success
        case clientError
        case serverError
        case other
    }

    static func statusCategory(for status: Int) -> HTTPStatusCategory {
        switch status {
        case 200..<300:
            return .success
        case 400..<500:
            return .clientError
        case 500..<600:
            return .serverError
        default:
            return .other
        }
    }

    static func operationLabel(method: String, tool: String?) -> String {
        let cleanMethod = method.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTool = tool?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanTool, !cleanTool.isEmpty {
            return cleanMethod.isEmpty ? cleanTool : "\(cleanMethod) · \(cleanTool)"
        }
        return cleanMethod.isEmpty ? "Request" : cleanMethod
    }

    static func timestampText(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

enum AppLifecyclePolicy {
    static func shouldDeferTermination(
        hasPendingLibraryRemovalCleanup: Bool,
        agentServerIsRunning: Bool,
        agentServerIsBusy: Bool
    ) -> Bool {
        hasPendingLibraryRemovalCleanup || agentServerIsRunning || agentServerIsBusy
    }

    static func parseInitialSettingsTab(arguments: [String]) -> NeonInkSettingsTab? {
        guard let index = arguments.firstIndex(of: "--open-settings"),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        return NeonInkSettingsTab.fromLaunchArgument(arguments[index + 1])
    }

    static func parseInitialMiddlePane(arguments: [String]) -> WorkspaceMiddlePane? {
        guard let index = arguments.firstIndex(of: "--open-pane"),
              arguments.indices.contains(index + 1) else {
            return nil
        }
        switch arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "documents", "library", "libraries":
            return .documents
        case "search":
            return .search
        case "inbox", "review-inbox", "reviewinbox":
            return .reviewInbox
        case "changes", "recently-changed", "recentlychanged", "recent":
            return .recentlyChanged
        default:
            return nil
        }
    }
}

@MainActor
@Observable
final class AppSceneCoordinator {
    let files = MarkdownWindows()
    var selectedSettingsTab: NeonInkSettingsTab
    var requestedPaneFocus: WorkspaceMiddlePane?

    func showPane(_ pane: WorkspaceMiddlePane, in store: AppStore) {
        store.isDistractionFree = false
        switch pane {
        case .documents: store.middlePane = .documents
        case .search: store.selectSearch()
        case .reviewInbox: store.selectReviewInbox()
        case .recentlyChanged: store.selectRecentlyChanged()
        }
        requestedPaneFocus = pane
    }

    @ObservationIgnored private var openMainWindowAction: (() -> Void)?
    private(set) var hasStartedAgentService = false
    private(set) var hasHandledInitialSettingsLaunch = false
    private(set) var isTerminating = false
    private(set) var hasRepliedToTermination = false
    private var terminationCleanupTask: Task<Void, Never>?
    private var terminationTimeoutTask: Task<Void, Never>?

    init(selectedSettingsTab: NeonInkSettingsTab = .reading) {
        self.selectedSettingsTab = selectedSettingsTab
    }

    func registerMainWindow(_ action: @escaping () -> Void) {
        openMainWindowAction = action
    }

    @discardableResult
    func openMainWindow() -> Bool {
        guard let action = openMainWindowAction else {
            return false
        }
        action()
        return true
    }

    func startAgentServiceOnce(_ start: @escaping @MainActor () async -> Void) {
        guard !hasStartedAgentService else {
            return
        }
        hasStartedAgentService = true
        Task { @MainActor in
            await start()
        }
    }

    func consumeInitialSettingsTabIfNeeded(_ tab: NeonInkSettingsTab?) -> NeonInkSettingsTab? {
        guard !hasHandledInitialSettingsLaunch, let tab else {
            return nil
        }
        hasHandledInitialSettingsLaunch = true
        return tab
    }

    /// Replies at most once. Cleanup must yield the main actor for the timeout to run.
    /// Separate tasks let termination finish while suspended cleanup ignores cancellation.
    /// A task group would wait for that cleanup to return.
    @discardableResult
    func beginBoundedTermination(
        timeout: Duration = .seconds(3),
        cleanup: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor () -> Void
    ) -> Bool {
        guard !isTerminating else {
            return false
        }
        isTerminating = true

        terminationCleanupTask = Task { @MainActor [weak self] in
            await cleanup()
            self?.finishTermination(reply: reply)
        }

        terminationTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finishTermination(reply: reply)
        }

        return true
    }

    private func finishTermination(reply: @MainActor () -> Void) {
        guard !hasRepliedToTermination else {
            return
        }
        hasRepliedToTermination = true
        terminationCleanupTask?.cancel()
        terminationTimeoutTask?.cancel()
        terminationCleanupTask = nil
        terminationTimeoutTask = nil
        reply()
    }
}
