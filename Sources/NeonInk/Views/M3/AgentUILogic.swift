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
        case .suggestions: "suggestions write by voice OpenRouter key AI utility model questions and rewrites service ask my notes format text autocomplete complete type ahead writing Tab libraries edit by voice dictation prompt agent instructions writing style"
        case .agents: "Codex CLI Claude Code Cursor Grok Bot Grokbot custom connector This computer Desktop extension MCP server URL token replace revoke port connect app plugin prompt setup access permissions libraries sharing exclusions reset Command Line Launch at Login Activity"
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

    struct MenuBar {
        let icon: AgentMenuBarIcon
        let accessibilityTitle: String

        init(status: StatusTone, update: AvailableUpdateReminder?) {
            var title = "Neon Ink Agents"
            switch status {
            case .running:
                icon = update == nil ? .drop : .update
            case .paused:
                icon = .dimmed
                title += ", Paused"
            case .error:
                icon = .warning
                title += ", Server error"
            case .busy:
                icon = .drop
                title += ", Updating server"
            case .inactive:
                icon = .dimmed
                title += ", Stopped"
            }

            // A server warning takes priority on the icon. The update action stays in the menu.
            if let update {
                let version = update.displayVersionLabel
                title += version.isEmpty ? ", Update available" : ", Update available (\(version))"
            }
            accessibilityTitle = title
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
        /// File access on its own, for the connection result.
        let access: String
    }

    static func sharingScope(
        libraries: [LibraryRecord],
        grantStatuses: [UUID: MCPGrantStatus],
        offlineLibraryIDs: Set<UUID>,
        storeErrorMessage: String?,
        serving: Bool
    ) -> SharingScope {
        func unavailable(_ detail: String, label: String? = nil) -> SharingScope {
            SharingScope(accessibleCount: 0, label: label, access: detail)
        }
        guard storeErrorMessage == nil else {
            return unavailable("Library access is blocked until sharing settings are repaired.")
        }
        guard serving else {
            return unavailable("Agents can’t access your libraries through Neon Ink.")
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
        return SharingScope(
            accessibleCount: count, label: count == 1 ? "1 library shared" : "\(count) libraries shared",
            access: access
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

    // MARK: - Connecting an app

    static func setupStep(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex, .codexApp: "The copy includes your token. Add this entry to your personal ~/.codex/config.toml file."
        case .cursor: "The copy includes your token. Add this entry to your personal ~/.cursor/mcp.json file."
        case .claudeCode: "The copy includes your token. Add neonink under mcpServers in your personal ~/.claude.json. Keep it out of the project’s .mcp.json."
        case .stdio, .generic: "The copy includes your token. Paste it only in the app’s private MCP settings."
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
