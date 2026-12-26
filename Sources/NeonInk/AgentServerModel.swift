import AppKit
import NeonInkCore
import NeonInkMCP
import Observation
import ServiceManagement

struct AgentActivity: Identifiable {
    let id = UUID()
    let timestamp = Date()
    let client: String?
    let method: String
    let tool: String?
    let status: Int
    let outcome: MCPToolOutcome?
}

protocol AgentEndpoint: Sendable {
    func start(port: Int) async throws -> Int
    func stop() async
    func notifyLibrariesChanged() async
}

extension MCPHTTPService: AgentEndpoint {}

/// One per workspace, independent of the number and lifetime of its windows.
@MainActor
@Observable
final class AgentServerModel {
    typealias Factory = @MainActor (MCPLiveToolHandler, String, @escaping MCPHTTPObserver) -> any AgentEndpoint

    private weak var store: AppStore?
    private let defaults: UserDefaults
    private let preferencesKey: String
    private let tokens: any MCPTokenStore
    private let makeService: Factory
    private var service: (any AgentEndpoint)?
    private var stopping: Task<Void, Never>?
    @ObservationIgnored private var waitingTransitions: [CheckedContinuation<Void, Never>] = []
    private var generation = 0
    private var didStart = false
    private var terminating = false
    private var copiedTokenChange: Int?

    private(set) var enabled: Bool
    private(set) var port: Int
    private(set) var hasToken: Bool
    private(set) var isPaused = false
    private(set) var isBusy = false
    private(set) var isRunning = false
    private(set) var launchAtLogin = false
    private(set) var launchAtLoginMessage: String?
    private(set) var changingLoginItem = false
    var isStopping: Bool { stopping != nil }
    private(set) var errorMessage: String?
    private(set) var activeSubscriptions = 0
    private(set) var activity: [AgentActivity] = []
    let canLaunchAtLogin: Bool

    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }
    var statusText: String {
        if isBusy { return "Updating…" }
        if !enabled { return "Off" }
        if isPaused { return "Paused" }
        return isRunning ? "Running" : "Stopped"
    }

    var recentClients: [String] {
        var seen: Set<String> = []
        return activity.compactMap(\.client).filter { seen.insert($0).inserted }
    }

    init(
        store: AppStore,
        defaults: UserDefaults = .standard,
        tokens: (any MCPTokenStore)? = nil,
        makeService: @escaping Factory = { handler, token, observer in
            MCPHTTPService(handler: handler, token: token, onEvent: observer)
        }
    ) {
        let file = store.persistence.fileURL.standardizedFileURL
        let key = "agentServer." + DocumentRevisionHasher.sha256Hex(data: Data(file.path.utf8))
        let preferences = defaults.dictionary(forKey: key)
        let preferredPort = preferences?["port"] as? Int ?? MCPServerConfiguration.defaultPort
        self.store = store
        self.defaults = defaults
        self.preferencesKey = key
        self.tokens = tokens ?? KeychainMCPTokenStore(stateURL: file)
        self.makeService = makeService
        self.enabled = preferences?["enabled"] as? Bool ?? false
        self.hasToken = preferences?["hasToken"] as? Bool ?? false
        self.port = (1024...65535).contains(preferredPort) ? preferredPort : MCPServerConfiguration.defaultPort
        self.canLaunchAtLogin = Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier == "app.neonink.NeonInk"
            && file == PersistenceStore().fileURL.standardizedFileURL
        refreshLaunchAtLoginStatus()
    }

    private func savePreferences() {
        defaults.set(["enabled": enabled, "port": port, "hasToken": hasToken], forKey: preferencesKey)
    }

    private enum TokenAction { case load, createIfMissing, rotate, revoke }

    func startIfEnabled() async {
        guard !didStart else { return }
        didStart = true
        if enabled { await transition {} }
    }

    func setEnabled(_ value: Bool) async {
        await transition(value ? .createIfMissing : .load) {
            enabled = value
            isPaused = false
        }
    }

    func setPaused(_ value: Bool) async {
        guard enabled else { return }
        await transition { isPaused = value }
    }

    func setPort(_ value: Int) async {
        guard (1024...65535).contains(value) else {
            errorMessage = "Choose a port between 1024 and 65535."
            return
        }
        await transition { port = value }
    }

    func rotateToken() async {
        await transition(.rotate) {}
    }

    func revokeToken() async {
        await transition(.revoke) {
            enabled = false
            isPaused = false
        }
    }

    /// Retire existing connections before changing any credentials. Keychain
    /// calls can prompt, so they never run on the UI thread.
    private func transition(
        _ action: TokenAction = .load,
        change: () -> Void
    ) async {
        guard !terminating else { return }
        // The menu and Settings can issue actions concurrently. In particular,
        // a confirmed revocation must not get dropped while a bind is pending.
        if isBusy {
            await withCheckedContinuation { waitingTransitions.append($0) }
        } else {
            isBusy = true
        }
        defer {
            if waitingTransitions.isEmpty {
                isBusy = false
            } else {
                waitingTransitions.removeFirst().resume()
            }
        }
        guard !terminating else { return }
        errorMessage = nil
        change()
        savePreferences()
        await stopListening()
        if action == .rotate || action == .revoke { clearTokenCopy() }
        guard !terminating else { return }

        let token: String?
        do {
            if action == .revoke {
                try await Task.detached { [tokens] in try tokens.remove() }.value
                hasToken = false
                savePreferences()
                return
            }
            guard action == .rotate || (enabled && !isPaused) else { return }
            token = try await Task.detached { [tokens] () throws -> String? in
                if action == .rotate { return try tokens.replace() }
                if let saved = try tokens.load() { return saved }
                return action == .createIfMissing ? try tokens.replace() : nil
            }.value
            hasToken = token != nil
            savePreferences()
        } catch {
            errorMessage = "Couldn’t access the server token in Keychain. The server is stopped. Check Keychain access and try again."
            return
        }

        guard !terminating, enabled, !isPaused, let store else { return }
        guard let token else {
            errorMessage = "The saved token is missing. Generate a new token to start the server."
            return
        }

        let current = generation
        let next = makeService(store.makeMCPToolHandler(), token) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.record(event)
            }
        }
        service = next
        do {
            _ = try await next.start(port: port)
            guard generation == current else { return }
            isRunning = true
        } catch {
            guard generation == current else { return }
            await stopListening()
            errorMessage = "Couldn’t start the local server on port \(port). Check that the port is available or choose another."
        }
    }

    private func stopListening() async {
        generation += 1
        if isRunning { store?.researchService.invalidateAgentRequests() }
        isRunning = false
        activeSubscriptions = 0
        if let stopping {
            await stopping.value
            return
        }
        guard let previous = service else { return }
        service = nil
        let task = Task { await previous.stop() }
        stopping = task
        await task.value
        stopping = nil
    }

    func prepareToQuit() {
        terminating = true
        clearTokenCopy()
    }

    func shutdown() async {
        prepareToQuit()
        await stopListening()
    }

    func librariesChanged() {
        guard let service, isRunning else { return }
        Task { await service.notifyLibrariesChanged() }
    }

    func record(_ event: MCPHTTPEvent) {
        switch event {
        case .subscriptions(let count):
            activeSubscriptions = count
        case .request(let method, let tool, let client, let status, let outcome):
            activity.insert(AgentActivity(client: client, method: method, tool: tool, status: status, outcome: outcome), at: 0)
            if activity.count > 100 { activity.removeLast() }
        }
    }

    func clearActivity() {
        activity.removeAll()
    }

    func copyToken() async -> Bool {
        guard !isBusy, !terminating else { return false }
        let current = generation
        let token: String?
        do {
            token = try await Task.detached { [tokens] in try tokens.load() }.value
        } catch {
            // A cancelled Keychain prompt is a copy error, not a server error.
            return false
        }
        guard current == generation, !isBusy, !terminating else { return false }
        guard let token else {
            hasToken = false
            savePreferences()
            clearTokenCopy()
            if isRunning {
                errorMessage = "The token is missing from Keychain. Create a new token to restart the server."
                await stopListening()
            }
            return false
        }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        guard board.setString(token, forType: .string) else { return false }
        let change = board.changeCount
        copiedTokenChange = change
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if self?.copiedTokenChange == change { self?.clearTokenCopy() }
        }
        return true
    }

    private func clearTokenCopy() {
        guard let copiedTokenChange else { return }
        if NSPasteboard.general.changeCount == copiedTokenChange {
            NSPasteboard.general.clearContents()
        }
        self.copiedTokenChange = nil
    }

    func refreshLaunchAtLoginStatus() {
        guard canLaunchAtLogin else { return }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        launchAtLoginMessage = status == .requiresApproval
            ? "Allow Neon Ink in System Settings → General → Login Items & Extensions." : nil
    }

    func setLaunchAtLogin(_ value: Bool) async {
        guard canLaunchAtLogin, !changingLoginItem, !terminating else { return }
        changingLoginItem = true
        defer { changingLoginItem = false }
        let app = SMAppService.mainApp
        do {
            if value {
                try app.register()
            } else {
                try await app.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            refreshLaunchAtLoginStatus()
            if launchAtLoginMessage == nil {
                launchAtLoginMessage = "Couldn’t update login items. Check System Settings → General → Login Items & Extensions."
            }
        }
    }
}
