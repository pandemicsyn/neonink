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

    var title: String {
        switch self {
        case .reading: "Reading"
        case .appearance: "Appearance"
        case .privacy: "Privacy"
        case .research: "Research"
        case .agents: "Agents"
        }
    }

    var systemImage: String {
        switch self {
        case .reading: "book"
        case .appearance: "paintpalette"
        case .privacy: "hand.raised"
        case .research: "globe"
        case .agents: "dot.radiowaves.left.and.right"
        }
    }

    private var keywords: String {
        switch self {
        case .reading: "font typography typeface text size line spacing measure column width"
        case .appearance: "General Dock app icon themes light dark system colors palette import export landscape background empty reader motion speed light animated still plain aurora"
        case .privacy: "Sentry share diagnostics crashes errors render timings JavaScript HTML files reports previews scripts"
        case .research: "Exa key web search Collect credits spending budget monthly limit libraries"
        case .agents: "Claude Desktop extension MCP server URL token replace port connect app access permissions libraries sharing exclusions reset"
        }
    }

    func matches(_ query: String) -> Bool {
        let terms = "\(title) \(keywords)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { terms.localizedStandardContains(String($0)) }
    }

    static func fromLaunchArgument(_ value: String) -> Self? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "reading", "typography": .reading
        case "appearance", "themes", "general", "icon", "app icon": .appearance
        case "privacy", "html", "reports", "privacy & reports": .privacy
        case "research", "exa": .research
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
        guard let first = libraryNames.first else {
            guard disconnected == 0 else {
                return "Exa spending is on for \(disconnected) disconnected \(disconnected == 1 ? "library" : "libraries"). After you reconnect, any connected agent can spend your credits and send note text to Exa without asking, even with Read Only access. Change this in Settings → Research."
            }
            return "Agents can’t spend Exa credits. You can allow this for each shared library in Settings → Research."
        }
        let place = libraryNames.count == 1 ? first : "\(libraryNames.count) shared libraries"
        var text = "Exa spending is on for \(place). Any connected agent can spend your credits and send note text to Exa without asking, even with Read Only access. Change this in Settings → Research."
        if disconnected > 0 {
            text += " It’s also on for \(disconnected) disconnected \(disconnected == 1 ? "library" : "libraries")."
        }
        if limitReached {
            text += " Searches are paused because they would exceed this month’s limit."
        } else if !serving {
            text += " Agents can’t search until the server is running."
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
        let detail: String

        var label: String {
            accessibleCount == 1 ? "1 library shared" : "\(accessibleCount) libraries shared"
        }
    }

    static func sharingScope(
        libraries: [LibraryRecord],
        grantStatuses: [UUID: MCPGrantStatus],
        offlineLibraryIDs: Set<UUID>,
        storeErrorMessage: String?,
        serving: Bool
    ) -> SharingScope {
        guard storeErrorMessage == nil else {
            return SharingScope(accessibleCount: 0, detail: "Library access is blocked until sharing settings are repaired.")
        }
        let count = libraries.filter {
            !offlineLibraryIDs.contains($0.id) && (grantStatuses[$0.id] ?? .off).effectiveLevel != .off
        }.count
        let detail: String
        if count == 0 {
            detail = "Nothing is shared yet. Starting the server grants no new access."
        } else if serving {
            detail = "Pause stops all clients and keeps your permissions."
        } else {
            detail = count == 1
                ? "One saved permission takes effect when the server runs."
                : "\(count) saved permissions take effect when the server runs."
        }
        return SharingScope(accessibleCount: serving ? count : 0, detail: detail)
    }

    static func setupStep(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex: "Add the example to ~/.codex/config.toml. Replace any existing neonink entry."
        case .claudeCode: "Add neonink under mcpServers in .mcp.json at the root of your trusted project."
        case .cursor: "Add neonink under mcpServers in .cursor/mcp.json in your trusted project."
        case .stdio: "For apps that start a local command. Add neonink to your app’s MCP settings and adapt the variable syntax."
        case .generic: "For apps that support MCP 2026-07-28 over HTTP. Use the example in your app’s MCP settings. Adapt the variable syntax to send NEON_INK_MCP_TOKEN as a Bearer token in the Authorization header."
        }
    }

    static func tokenStep(for client: MCPClientConfiguration) -> String {
        switch client {
        case .codex:
            "In Terminal, type export NEON_INK_MCP_TOKEN=\"$(pbpaste)\". Choose Copy Token, then press Return in Terminal. Start Codex from that shell. For the Codex app, use the login under Command Line instead."
        case .claudeCode:
            "In Terminal, type export NEON_INK_MCP_TOKEN=\"$(pbpaste)\". Choose Copy Token, then press Return in Terminal. Start \(client.title) from that shell."
        case .cursor, .stdio:
            "Use the login under Command Line once to save the token in Keychain. Or set NEON_INK_MCP_TOKEN in the environment that launches the app, then quit and reopen it."
        case .generic:
            "Set NEON_INK_MCP_TOKEN in the environment that launches the app, then quit and reopen it. Apps opened from the Dock may miss shell variables."
        }
    }

    static func libraryStatusBadge(
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?,
        serving: Bool = true
    ) -> LibraryBadge {
        if storeErrorMessage != nil || grantStatus.isBlocked {
            return LibraryBadge(label: "Blocked", tone: .warning)
        }
        if isOffline {
            return LibraryBadge(label: "Offline", tone: .warning)
        }
        let level = grantStatus.effectiveLevel
        if level != .off && !serving {
            return LibraryBadge(label: "Inactive · \(level.displayName)", tone: .neutral)
        }
        return LibraryBadge(
            label: level.displayName,
            tone: level == .off ? .neutral : .active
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

    /// Runs `cleanup` with a genuine wall-clock timeout and guarantees `reply` is invoked at most once.
    ///
    /// Unlike `withTaskGroup`, if `cleanup` blocks or ignores cancellation, the timeout task still
    /// completes termination and cancels the cleanup task instead of waiting for it to return.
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
