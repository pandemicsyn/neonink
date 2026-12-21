import Foundation
import NeonInkCore
import Observation

enum NeonInkSceneID {
    static let mainWindow = "neonink-main"
}

enum NeonInkSettingsTab: String, CaseIterable, Hashable, Sendable {
    case general
    case reading
    case appearance
    case privacy
    case agents

    var title: String {
        switch self {
        case .general: "General"
        case .reading: "Reading"
        case .appearance: "Appearance"
        case .privacy: "Privacy & Reports"
        case .agents: "Agents"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .reading: "book"
        case .appearance: "paintpalette"
        case .privacy: "hand.raised"
        case .agents: "dot.radiowaves.left.and.right"
        }
    }

    private var keywords: String {
        switch self {
        case .general: "Dock app icon"
        case .reading: "font typography typeface text size line spacing measure column width"
        case .appearance: "themes light dark system colors palette import export"
        case .privacy: "Sentry share diagnostics crashes errors render timings JavaScript HTML previews scripts"
        case .agents: "MCP server token port connect access permissions libraries sharing exclusions"
        }
    }

    func matches(_ query: String) -> Bool {
        let terms = "\(title) \(keywords)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { terms.localizedStandardContains(String($0)) }
    }

    static func fromLaunchArgument(_ value: String) -> Self? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "general", "icon": .general
        case "reading", "typography": .reading
        case "appearance", "themes": .appearance
        case "privacy", "reports", "privacy & reports": .privacy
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

    static func sharedLibrariesSummary(
        libraries: [LibraryRecord],
        grantStatuses: [UUID: MCPGrantStatus],
        offlineLibraryIDs: Set<UUID>,
        storeErrorMessage: String?
    ) -> String {
        if libraries.isEmpty {
            return "No libraries connected"
        }
        if storeErrorMessage != nil {
            return "All libraries private (configuration needs attention)"
        }
        let sharedCount = libraries.filter { library in
            guard !offlineLibraryIDs.contains(library.id) else {
                return false
            }
            let status = grantStatuses[library.id] ?? .off
            return status.effectiveLevel != .off
        }.count

        if sharedCount == 0 {
            return "All libraries private"
        }
        return "\(sharedCount) of \(libraries.count) \(libraries.count == 1 ? "library" : "libraries") shared"
    }

    static func libraryStatusBadge(
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?
    ) -> LibraryBadge {
        if storeErrorMessage != nil || grantStatus.isBlocked {
            return LibraryBadge(label: "Blocked", tone: .warning)
        }
        if isOffline {
            return LibraryBadge(label: "Offline", tone: .warning)
        }
        let level = grantStatus.effectiveLevel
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
    static func shouldTerminateAfterLastWindowClosed(agentServerEnabled: Bool) -> Bool {
        !agentServerEnabled
    }

    static func shouldDeferTermination(
        hasPendingLibraryRemovalCleanup: Bool,
        agentServerIsRunning: Bool,
        agentServerIsBusy: Bool
    ) -> Bool {
        hasPendingLibraryRemovalCleanup || agentServerIsRunning || agentServerIsBusy
    }

    static func shouldReopenMainWindow(hasVisibleWindows: Bool) -> Bool {
        !hasVisibleWindows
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
        case "recently-changed", "recentlychanged", "recent":
            return .recentlyChanged
        default:
            return nil
        }
    }
}

@MainActor
@Observable
final class AppSceneCoordinator {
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
