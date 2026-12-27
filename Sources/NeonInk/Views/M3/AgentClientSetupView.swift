import AppKit
import NeonInkMCP
import SwiftUI

/// Walks through connecting one app, from the example to its first request.
struct AgentClientSetupView: View {
    let store: AppStore
    let helper: URL?
    let showLibraryAccess: () -> Void

    @State private var client: MCPClientConfiguration
    @State private var copied: CopiedItem?
    @State private var tokenCopyFailed = false
    @State private var feedbackResetTask: Task<Void, Never>?

    private enum CopiedItem { case example, command, token }

    init(
        store: AppStore, client: MCPClientConfiguration = .codex,
        helper: URL? = CLIInstallation.helper(app: Bundle.main.bundleURL),
        showLibraryAccess: @escaping () -> Void
    ) {
        self.store = store
        self.helper = helper
        self.showLibraryAccess = showLibraryAccess
        _client = State(initialValue: client)
    }

    private var agentServer: AgentServerModel { store.agentServer }

    private var delivery: AgentServicePresentation.TokenDelivery {
        AgentServicePresentation.tokenDelivery(for: client, port: agentServer.port, helper: helper?.path ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Agent app", selection: $client) {
                ForEach(MCPClientConfiguration.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Text(AgentServicePresentation.setupSummary(for: client)).foregroundStyle(.secondary)
            Text(store.agentSpendingNotice)

            if let requirement = agentServer.setupRequirement {
                Text(requirement)
                if agentServer.enabled && !agentServer.hasToken && !agentServer.isBusy && !agentServer.isPaused && !agentServer.revocationPending {
                    Button("Create Token") { Task { await agentServer.rotateToken() } }
                }
            } else if client.usesHelper && helper == nil {
                Text("This connection uses the helper inside Neon Ink. Move Neon Ink to Applications and open it there. If you still see this message, reinstall it from neonink.app.")
            } else {
                steps
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: agentServer.setupRequirement == nil, initial: true) { _, ready in
            if ready { agentServer.showSetupCheck() }
        }
        .onChange(of: client) { _, _ in
            resetFeedback()
            agentServer.beginSetupCheck()
        }
        // A new port or token makes earlier copies out of date.
        .onChange(of: agentServer.port) { _, _ in resetFeedback() }
        .onChange(of: agentServer.isBusy) { _, _ in resetFeedback() }
        .onDisappear { resetFeedback() }
    }

    // MARK: - Steps

    @ViewBuilder
    private var steps: some View {
        let example = client.snippet(port: agentServer.port, helper: helper?.path ?? "")
        card {
            step(1, "Add Neon Ink to \(AgentServicePresentation.appName(for: client))") {
                copyButton("Copy Example", item: .example) { copy(example, as: .example) }
                    .accessibilityLabel("Copy \(client.title) Configuration Example")
            } content: {
                Text(AgentServicePresentation.setupStep(for: client)).foregroundStyle(.secondary).textSelection(.enabled)
                DisclosureGroup("Preview example without token") {
                    ScrollView(.horizontal) {
                        Text(example).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
        }
        card {
            if let command = delivery.command {
                step(2, "Paste this line in Terminal, but don’t press Return yet") {
                    copyButton("Copy Command", item: .command) { copy(command, as: .command) }
                } content: {
                    AgentCommandText(command: command)
                    Text("It reads the token from your clipboard when you press Return.").foregroundStyle(.secondary)
                }
                Divider()
                step(3, "Copy the token here, then press Return in Terminal") { tokenButton } content: { tokenDetails }
            } else {
                step(2, "Supply the token") { tokenButton } content: { tokenDetails }
            }
        }
        connectionResult(number: delivery.command == nil ? 3 : 4)
    }

    private var tokenButton: some View {
        copyButton("Copy Token", item: .token, icon: "key") { copyToken() }
    }

    @ViewBuilder
    private var tokenDetails: some View {
        Text(AgentServicePresentation.tokenStep(for: client)).textSelection(.enabled)
        Text(delivery.command == nil
            ? "Keep the token private. Neon Ink clears it from your clipboard after one minute."
            : "Keep the token private. It leaves your clipboard after one minute. If it expires or you copy something else, choose Copy Token again before you press Return. If you already pressed Return, repeat steps 2 and 3.")
            .foregroundStyle(.secondary)
        if tokenCopyFailed {
            Text("Couldn’t copy the token. Unlock your login keychain and try again.")
        }
    }

    // MARK: - Connection

    @ViewBuilder
    private func connectionResult(number: Int) -> some View {
        switch agentServer.setupCheck {
        case .idle:
            card {
                step(number, "Check the connection") {
                    Button("Check Connection") { agentServer.beginSetupCheck() }
                } content: { EmptyView() }
            }
        case .waiting(_, let problem):
            card {
                step(number, "Check the connection") { EmptyView() } content: {
                    Text("Waiting for a request with the shared token…")
                    switch problem {
                    case .token:
                        Text(AgentServicePresentation.tokenRecovery(for: client))
                    case .version:
                        Text("A client with the right token uses an older MCP version. Copy the example again and replace the old entry. For other apps, choose Generic stdio.")
                    case nil:
                        Text("Ask the agent to run list_libraries.").foregroundStyle(.secondary)
                    }
                }
            }
        case .confirmed(let date, let name):
            let scope = store.agentSharingScope
            card(tint: .green) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(AgentServicePresentation.connectionTitle(at: date)).font(.headline)
                        Text(AgentServicePresentation.connectionIdentity(reportedName: name))
                        Text(scope.access)
                        Text(AgentServicePresentation.connectionNextStep(
                            for: client, reportedName: name, accessibleCount: scope.accessibleCount
                        )).foregroundStyle(.secondary)
                        HStack {
                            Button(scope.accessibleCount == 0 ? "Choose Library Access" : "Review Library Access", action: showLibraryAccess)
                            Button("Check Again") { agentServer.beginSetupCheck() }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Layout

    private func step(
        _ number: Int, _ title: String,
        @ViewBuilder action: () -> some View, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(number). \(title)").font(.headline).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                action().fixedSize()
            }
            content()
        }
    }

    private func card(tint: Color = .primary, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(tint == .primary ? 0.035 : 0.10), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(tint == .primary ? 0.08 : 0.30)) }
    }

    private func copyButton(_ title: String, item: CopiedItem, icon: String = "doc.on.doc", action: @escaping () -> Void) -> some View {
        Button(copied == item ? "Copied" : title, systemImage: copied == item ? "checkmark" : icon, action: action)
    }

    // MARK: - Clipboard

    private func copy(_ text: String, as item: CopiedItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        agentServer.beginSetupCheck()
        show(item)
    }

    private func copyToken() {
        Task {
            let succeeded = await agentServer.copyToken()
            if succeeded {
                agentServer.beginSetupCheck()
                show(.token)
            } else {
                resetFeedback()
                tokenCopyFailed = agentServer.hasToken
            }
        }
    }

    private func show(_ item: CopiedItem) {
        resetFeedback()
        copied = item
        feedbackResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            copied = nil
        }
    }

    private func resetFeedback() {
        feedbackResetTask?.cancel()
        feedbackResetTask = nil
        copied = nil
        tokenCopyFailed = false
    }
}

/// A command someone can check, select or copy. Neon Ink never runs it.
struct AgentCommandText: View {
    let command: String

    var body: some View {
        Text(command)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }
}
