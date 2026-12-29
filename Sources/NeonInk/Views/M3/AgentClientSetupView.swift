import AppKit
import NeonInkMCP
import SwiftUI

struct AgentStartButton: View {
    let server: AgentServerModel

    var body: some View {
        if server.isBusy {
            ProgressView().controlSize(.small).accessibilityLabel("Updating the server")
        } else if !server.revocationPending {
            if server.isPaused {
                Button("Resume") { Task { await server.setPaused(false) } }
            } else if !server.enabled {
                Button("Turn On Server") { Task { await server.setEnabled(true) } }
            } else if !server.isRunning {
                Button("Retry") { Task { await server.setEnabled(true) } }
            }
        }
    }
}

enum AgentSetupMethod: String, Identifiable {
    case plugin = "Codex Plugin"
    case prompt = "View Prompt"
    case terminal = "Terminal Command"
    case replace = "Replace Existing Connection"
    case configuration = "Configuration"
    case local = "Local Command"
    case customConnector = "Custom Connector"
    case manual = "Manual Setup"
    case http = "HTTP Setup"

    var id: Self { self }

    static func choices(for app: AgentApp, codexInstalled: Bool) -> [Self] {
        switch app {
        case .codex: (codexInstalled ? [.plugin] : []) + [.prompt, .terminal, .manual]
        case .claudeCode: [.terminal, .replace, .manual]
        case .cursor: [.configuration, .manual]
        case .grokBot: [.customConnector]
        case .other: [.local, .http]
        case .claudeDesktop: []
        }
    }

    var action: String {
        switch self {
        case .plugin: "Open in Codex"
        case .prompt: "Copy Prompt"
        case .terminal, .replace, .customConnector: "Copy Command"
        case .configuration, .local, .manual, .http: "Copy Configuration"
        }
    }

    var needsSignIn: Bool { self != .manual && self != .http }

    func payload(for app: AgentApp, port: Int, helper path: String) -> String {
        switch self {
        case .plugin: return ""
        case .prompt: return CodexPlugin.prompt
        case .customConnector:
            // Grok Bot takes a path and arguments in separate fields. No shell quoting.
            return path
        case .terminal, .replace:
            if app == .codex { return CodexPlugin.command }
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let add = "claude mcp add --scope local neonink --env NEON_INK_MCP_PORT=\(port) -- \(quoted) mcp"
            return self == .replace ? "claude mcp remove --scope local neonink && " + add : add
        case .configuration, .local:
            return MCPClientConfiguration.localSnippet(port: port, helper: path)
        case .manual, .http:
            let client: MCPClientConfiguration = self == .http ? .generic : app.configuration ?? .stdio
            return client.maskedConfiguration(port: port, helper: path)
        }
    }
}

struct GrokBotConnector {
    let port: Int
    var arguments: [String] {
        port == MCPServerConfiguration.defaultPort ? ["mcp"] : ["mcp", "--port", String(port)]
    }
}

/// Show just the selected app and method. A local sign-in is always explicit,
/// and a request from a client is reported separately from the handoff.
struct AgentClientSetupView: View {
    let store: AppStore
    let app: AgentApp
    let helper: URL?
    let methods: [AgentSetupMethod]
    let showLibraryAccess: () -> Void

    @State private var method: AgentSetupMethod
    @State private var previewPrompt = false
    @State private var feedback: String?
    @State private var failure: String?
    @State private var work: Task<Void, Never>?

    init(
        store: AppStore, app: AgentApp,
        helper: URL? = CLIInstallation.helper(app: Bundle.main.bundleURL),
        codexInstalled: Bool? = nil,
        showLibraryAccess: @escaping () -> Void
    ) {
        self.store = store
        self.app = app
        self.helper = helper
        self.showLibraryAccess = showLibraryAccess
        let installed = app == .codex && (codexInstalled ?? (app.installedURL != nil))
        let choices = AgentSetupMethod.choices(for: app, codexInstalled: installed)
        methods = choices
        _method = State(initialValue: choices.first ?? .manual)
    }

    private var server: AgentServerModel { store.agentServer }
    private var client: MCPClientConfiguration { method == .http ? .generic : app.configuration ?? .stdio }
    private var missingHelper: Bool { (client.usesHelper || method.needsSignIn) && helper == nil }
    /// Keep the review and buttons in place while a sign-in is in progress.
    private var ready: Bool {
        store.mcpAccessStoreErrorMessage == nil && (server.setupRequirement == nil || (work != nil && server.isServing))
    }

    private var title: String { app == .other ? "Set Up Another MCP App" : "Set Up \(app.name)" }

    var body: some View {
        AgentSheet(title: title, app: app, footer: actions) {
            VStack(alignment: .leading, spacing: 14) {
                if let error = store.mcpAccessStoreErrorMessage {
                    Text(error).foregroundStyle(.orange)
                } else if ready {
                    setup
                } else if let requirement = server.setupRequirement {
                    AgentAccessSummary(store: store)
                    Text(server.errorMessage ?? requirement)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            server.setupClient = client
            // Grok Bot and Other MCP app both use stdio. Keep their checks separate.
            if client == .stdio { server.beginSetupCheck() } else { server.showSetupCheck() }
        }
        .onChange(of: method) { _, _ in
            resetFeedback()
            previewPrompt = method == .prompt
            server.setupClient = client
        }
        .onChange(of: server.port) { _, _ in resetFeedback() }
        .onChange(of: server.isServing) { _, serving in
            if !serving { resetFeedback() }
        }
        .onDisappear { work?.cancel() }
    }

    @ViewBuilder
    private var actions: some View {
        if ready {
            Menu("Options") {
                if method == .prompt {
                    Button(previewPrompt ? "Hide Prompt" : "View Prompt") { previewPrompt.toggle() }
                }
                ForEach(methods.filter { $0 != method }) { option in
                    Button(option.rawValue) { method = option }
                }
                Divider()
                Button("Review Library Access", action: showLibraryAccess)
                Button("Check Connection") {
                    failure = nil
                    feedback = "Ask the app to list your shared libraries."
                    server.beginSetupCheck()
                }
            }.fixedSize().disabled(work != nil)
        }
        Spacer()
        if work != nil {
            ProgressView().controlSize(.small).accessibilityLabel("Preparing setup")
        }
        AgentSheetClose(title: feedback == nil && method.needsSignIn && !missingHelper ? "Cancel" : "Done") {
            work?.cancel()
        }
        if ready && !method.needsSignIn && !missingHelper {
            Button(method.action) { copyPrivateConfiguration() }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Includes the access token. Paste only in private settings.")
                .disabled(work != nil)
        } else if ready && method.needsSignIn && !missingHelper {
            if method == .plugin {
                Button("Copy Prompt") { prepare(.prompt) }
                    .help("Paste the prompt into a local Codex chat. It contains no token or library names.")
                    .accessibilityHint(AgentHelper.signInExplanation)
                    .disabled(work != nil)
            }
            Button(method.action) { prepare(method) }
                .buttonStyle(.borderedProminent)
                .accessibilityHint(AgentHelper.signInExplanation)
                .disabled(work != nil)
        } else if !ready && store.mcpAccessStoreErrorMessage == nil && work == nil {
            AgentStartButton(server: server)
        }
    }

    @ViewBuilder
    private var setup: some View {
        if missingHelper {
            Text("Move Neon Ink to Applications and open it there. If the helper is still missing, reinstall Neon Ink from neonink.app.")
        } else {
            if method.needsSignIn {
                Text(instructions).fixedSize(horizontal: false, vertical: true)
                if method == .customConnector { grokBotFields }
                AgentAccessSummary(store: store)
                Text(AgentHelper.signInExplanation)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if method == .terminal || method == .replace || (method == .prompt && previewPrompt) {
                    AgentCommandText(command: payload, selectable: false)
                }
            } else {
                AgentAccessSummary(store: store)
                Text(instructions).fixedSize(horizontal: false, vertical: true)
                AgentCommandText(command: payload, selectable: false)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            } else if let feedback, case .waiting(_, nil) = server.setupCheck {
                Text(feedback).fixedSize(horizontal: false, vertical: true)
            }
            connection
        }
    }

    private var instructions: String {
        switch method {
        case .plugin:
            "Open Codex to install the plugin, or paste the setup prompt into a chat on this Mac. The same plugin works in Terminal."
        case .prompt:
            "Choose Copy Prompt to prepare the plugin, then paste the prompt into a local Codex chat."
        case .terminal:
            app == .codex
                ? "Choose Copy Command to prepare the plugin, then run the command in Terminal."
                : "Run this command in Terminal from your project. If Claude Code says neonink already exists, choose Options → Replace Existing Connection."
        case .replace:
            "Run this command from the same project. It removes your local neonink settings for this project and adds the new connection."
        case .configuration:
            "Add the neonink entry to .cursor/mcp.json in your project. Keep your other servers."
        case .local:
            "Paste the configuration into the app’s MCP settings. For a server URL, choose Options → HTTP Setup."
        case .customConnector:
            "In Grok Bot, open Connect apps → Add a custom connector."
        case .manual, .http:
            AgentServicePresentation.setupStep(for: client)
        }
    }

    private var payload: String {
        method.payload(for: app, port: server.port, helper: helper?.path ?? "")
    }

    private var grokBotFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            GridRow {
                Text("Name").foregroundStyle(.secondary)
                Text("Neon Ink")
            }
            GridRow {
                Text("Type").foregroundStyle(.secondary)
                Text("Command")
            }
            GridRow {
                Text("Run on").foregroundStyle(.secondary)
                Text("This computer").fontWeight(.semibold)
            }
            GridRow {
                Text("Command").foregroundStyle(.secondary)
                Text(payload).font(.system(.callout, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
            }
            GridRow {
                Text("Arguments").foregroundStyle(.secondary)
                Text(GrokBotConnector(port: server.port).arguments.joined(separator: " "))
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            }
        }
    }

    private func copyPrivateConfiguration() {
        resetFeedback()
        work = Task {
            defer { work = nil }
            if await server.copyConfiguration(for: client, helper: helper?.path ?? "") {
                server.beginSetupCheck()
                feedback = "Configuration copied. Neon Ink clears it from the clipboard after one minute."
            } else if !Task.isCancelled {
                failure = "Couldn’t copy the configuration. Check Keychain access and try again."
            }
        }
    }

    @ViewBuilder
    private var connection: some View {
        switch server.setupCheck {
        case .idle:
            EmptyView()
        case .waiting(_, nil):
            if feedback != nil {
                Text("Waiting for an app to connect…").foregroundStyle(.secondary)
            }
        case .waiting(_, .some(let problem)):
            switch problem {
            case .token:
                Text(method.needsSignIn
                    ? "An app used an invalid token. Set it up again and check for an old NEON_INK_MCP_TOKEN setting."
                    : "An app used an invalid token. Copy the configuration again and update its private settings.")
            case .version:
                Text("An app uses an older MCP version. Set it up with the local command instead of HTTP.")
            }
        case .confirmed(let date, let name):
            VStack(alignment: .leading, spacing: 6) {
                Label(AgentServicePresentation.connectionTitle(at: date), systemImage: "checkmark.circle")
                    .font(.headline)
                Text(AgentServicePresentation.connectionIdentity(reportedName: name))
                Text(store.agentSharingScope.access)
                HStack {
                    Button("Review Library Access", action: showLibraryAccess)
                    Button("Check Again") {
                        feedback = "Ask the app to list your shared libraries."
                        server.beginSetupCheck()
                    }
                }
            }
        }
    }

    private func prepare(_ choice: AgentSetupMethod) {
        resetFeedback()
        let port = server.port
        let text = choice.payload(for: app, port: port, helper: helper?.path ?? "")
        work = Task {
            defer { work = nil }
            do {
                let link = try await server.signInHelper(port: port, forCodex: app == .codex)
                guard !Task.isCancelled, server.setupRequirement == nil, port == server.port else { return }
                switch choice {
                case .plugin:
                    guard let link else { throw CodexPlugin.Failure.prepare }
                    server.beginSetupCheck()
                    try await CodexPlugin.open(link)
                    feedback = "Finish installing in Codex, then ask it to list your shared libraries."
                case .prompt:
                    copy(text, confirmation: "Prompt copied. Paste it into a local Codex chat.")
                case .terminal, .replace:
                    copy(text, confirmation: "Command copied. Run it in Terminal, then restart \(app.name).")
                case .customConnector:
                    copy(text, confirmation: "Paste the command in Grok Bot, enter the arguments above, then choose Add plugin.")
                case .configuration, .local:
                    copy(text, confirmation: "Configuration copied. Restart the app after you add it.")
                case .manual, .http: break
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func copy(_ text: String, confirmation: String) {
        guard server.copySetupText(text) else {
            failure = "Couldn’t copy to the clipboard. Try again."
            return
        }
        failure = nil
        feedback = confirmation
        server.beginSetupCheck()
    }

    private func resetFeedback() {
        feedback = nil
        failure = nil
    }
}

struct AgentCommandText: View {
    let command: String
    var selectable = true

    var body: some View {
        Group {
            if selectable { Text(command).textSelection(.enabled) } else { Text(command) }
        }
        .font(.system(.callout, design: .monospaced))
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}
