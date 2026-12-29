import AppKit
import NeonInkMCP
import SwiftUI

struct AgentServerSettingsView: View {
    let agentServer: AgentServerModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var portDraft = ""
    @State private var copiedEndpoint = false
    @State private var tokenFeedback: String?
    @State private var feedbackResetTask: Task<Void, Never>?
    @State private var isRotateConfirmationPresented = false
    @State private var isRevokeConfirmationPresented = false

    private var portValidation: AgentPortValidationResult {
        AgentServerPortValidator.validate(portDraft)
    }

    private var canApplyPort: Bool {
        AgentServerPortValidator.canApply(
            draft: portDraft,
            currentPort: agentServer.port,
            isBusy: agentServer.isBusy
        )
    }

    private var hasUnsavedPortDraft: Bool {
        portDraft.trimmingCharacters(in: .whitespacesAndNewlines) != String(agentServer.port)
    }

    var body: some View {
        AgentSheet(title: "Server Settings") {
            VStack(alignment: .leading, spacing: 14) {
                Toggle(isOn: Binding(get: { agentServer.enabled }, set: { enabled in
                    Task { await agentServer.setEnabled(enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Run the MCP server").fontWeight(.medium)
                        Text("Turning it off stops access for all apps until you turn it on again.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Run the MCP server")
                .disabled(agentServer.isBusy || agentServer.revocationPending)
                if let message = agentServer.errorMessage { Text(message).foregroundStyle(.orange) }
                Divider()
                serverSection
                if agentServer.hasToken && !agentServer.revocationPending {
                    Divider()
                    HStack {
                        Text("Access token").fontWeight(.medium)
                        Spacer()
                        if agentServer.isServing {
                            Button("Copy Token") {
                                Task {
                                    tokenFeedback = await agentServer.copyToken()
                                        ? "Neon Ink clears the token from your clipboard after one minute."
                                        : "Couldn’t copy the token. Unlock your login keychain and try again."
                                }
                            }
                            .help("Paste the token only in the app’s private settings.")
                        }
                        Button("Replace Token…") { isRotateConfirmationPresented = true }
                        Button("Revoke & Turn Off…", role: .destructive) { isRevokeConfirmationPresented = true }
                    }
                    .controlSize(.small)
                    .disabled(agentServer.isBusy)
                    if let tokenFeedback {
                        Text(tokenFeedback).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear {
            portDraft = String(agentServer.port)
            agentServer.refreshLaunchAtLoginStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { agentServer.refreshLaunchAtLoginStatus() }
        }
        .onChange(of: agentServer.isServing) { _, _ in tokenFeedback = nil }
        .onChange(of: agentServer.port) { _, newPort in
            portDraft = String(newPort)
            copiedEndpoint = false
        }
        .onDisappear {
            feedbackResetTask?.cancel()
            feedbackResetTask = nil
        }
        .alert("Replace the access token?", isPresented: $isRotateConfirmationPresented) {
            Button("Replace Token", role: .destructive) {
                Task {
                    await agentServer.rotateToken()
                }
            }
            .disabled(agentServer.isBusy)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Apps using the old token will disconnect. Set them up again to restore access. Claude Desktop stays paired."
            )
        }
        .alert("Revoke access and turn off the server?", isPresented: $isRevokeConfirmationPresented) {
            Button("Revoke & Turn Off", role: .destructive) {
                Task {
                    await agentServer.revokeToken()
                }
            }
            .disabled(agentServer.isBusy)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This deletes the token, disconnects the Claude Desktop extension and turns off the server for all agents."
            )
        }
    }

    private var serverSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Streamable HTTP · MCP \(MCPServerConfiguration.protocolVersion)").font(.headline)

            HStack(alignment: .center, spacing: 12) {
                Text("Server URL")
                    .font(.subheadline)
                    .frame(width: 80, alignment: .leading)

                Text(agentServer.endpoint)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                Button {
                    copyEndpointURL()
                } label: {
                    Label(
                        copiedEndpoint ? "Copied" : "Copy URL",
                        systemImage: copiedEndpoint ? "checkmark" : "doc.on.doc"
                    )
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .accessibilityLabel("Copy Server URL")
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Port")
                        .font(.subheadline)

                    TextField("1024–65535", text: $portDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .frame(width: 72)
                        .disabled(agentServer.isBusy)
                        .onSubmit {
                            applyPortIfValid()
                        }
                        .accessibilityLabel("MCP Server Port")

                    if hasUnsavedPortDraft {
                        Button("Apply") {
                            applyPortIfValid()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canApplyPort)

                        Button("Reset") {
                            portDraft = String(agentServer.port)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(agentServer.isBusy)
                    }

                    Spacer(minLength: 0)
                }
                if portValidation.validPort != nil, portValidation.validPort != agentServer.port {
                    Text("After changing the port, set up your apps again. Claude Desktop updates automatically.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if hasUnsavedPortDraft && portValidation.validPort == agentServer.port {
                    Text("The server already uses this port.").font(.caption).foregroundStyle(.secondary)
                } else if !hasUnsavedPortDraft {
                    Text("Choose a port from 1024 to 65535.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let helper = AgentServerPortValidator.helperMessage(for: portValidation) {
                    Text(helper)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Launch at Login")
                        .font(.subheadline)
                    Text(
                        agentServer.canLaunchAtLogin
                            ? "Start Neon Ink when you sign in to macOS."
                            : "Requires running Neon Ink as an installed app."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let message = agentServer.launchAtLoginMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                Toggle(
                    "Launch at Login",
                    isOn: Binding(
                        get: { agentServer.launchAtLogin },
                        set: { newValue in
                            Task {
                                await agentServer.setLaunchAtLogin(newValue)
                            }
                        }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!agentServer.canLaunchAtLogin || agentServer.changingLoginItem)
                .accessibilityLabel("Launch Neon Ink at Login")
            }
        }
    }

    private func applyPortIfValid() {
        guard let validPort = portValidation.validPort,
              validPort != agentServer.port,
              !agentServer.isBusy else {
            return
        }
        Task {
            await agentServer.setPort(validPort)
        }
    }

    private func copyEndpointURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(agentServer.endpoint, forType: .string)
        copiedEndpoint = true
        scheduleFeedbackReset()
    }

    private func scheduleFeedbackReset() {
        feedbackResetTask?.cancel()
        feedbackResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            copiedEndpoint = false
        }
    }
}

struct AgentActivityView: View {
    let agentServer: AgentServerModel

    var body: some View {
        AgentSheet(title: "Activity") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    if agentServer.activeSubscriptions > 0 {
                        Text(AgentServicePresentation.subscriptionsLabel(count: agentServer.activeSubscriptions))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)

                    if !agentServer.activity.isEmpty {
                        Button("Clear") {
                            agentServer.clearActivity()
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Clear Activity")
                    }
                }

                if !agentServer.recentClients.isEmpty {
                    Text("Apps report their own names.").foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(agentServer.recentClients, id: \.self) { client in
                                Label(client, systemImage: "terminal")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.primary.opacity(0.06))
                                    )
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                                    )
                            }
                        }
                    }
                }

                if agentServer.activity.isEmpty {
                    Text("No requests in this session yet.")
                        .foregroundStyle(.secondary)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(agentServer.activity.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider()
                            }
                            activityRow(item)
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.025))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
            }
        }
    }

    private func activityRow(_ item: AgentActivity) -> some View {
        let statusColor = item.outcome == .failed ? Color.orange : httpStatusColor(for: item.status)
        let operation = AgentActivityFormatting.operationLabel(method: item.method, tool: item.tool)
        let timestamp = AgentActivityFormatting.timestampText(item.timestamp)

        return HStack(spacing: 10) {
            Text(timestamp)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)

            Text(AgentActivityFormatting.resultLabel(item.outcome, status: item.status))
                .help("HTTP \(item.status)")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule(style: .continuous)
                        .fill(statusColor.opacity(0.14))
                )
                .frame(width: 87, alignment: .center)

            Text(operation)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            if let client = item.client, !client.isEmpty {
                Text(client)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func httpStatusColor(for status: Int) -> Color {
        switch AgentActivityFormatting.statusCategory(for: status) {
        case .success: return .green
        case .clientError: return .orange
        case .serverError: return .red
        case .other: return .secondary
        }
    }
}
