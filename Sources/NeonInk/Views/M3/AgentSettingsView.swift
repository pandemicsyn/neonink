import AppKit
import NeonInkCore
import NeonInkMCP
import SwiftUI

struct AgentSettingsView: View {
    let store: AppStore
    let openResearch: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    @State private var portDraft: String
    @State private var desktopBlock: DesktopAvailability.Block?
    @State private var checkingDesktop = true
    @State private var confirmDesktop = false
    @State private var showConnection = false
    @State private var installFeedback: String?
    @State private var showAdvanced = false
    @State private var copiedEndpoint = false
    @State private var feedbackResetTask: Task<Void, Never>?

    @State private var isRotateConfirmationPresented = false
    @State private var isRevokeConfirmationPresented = false

    @State private var editingSharingLibrary: LibraryRecord?
    @State private var confirmResetSharing = false

    @AccessibilityFocusState private var libraryAccessFocused: Bool

    init(store: AppStore, openResearch: @escaping () -> Void = {}) {
        self.store = store
        self.openResearch = openResearch
        _portDraft = State(initialValue: String(store.agentServer.port))
    }

    private var agentServer: AgentServerModel {
        store.agentServer
    }

    private var serving: Bool { agentServer.isServing }

    private var statusTone: AgentServicePresentation.StatusTone {
        AgentServicePresentation.statusTone(
            enabled: agentServer.enabled,
            isRunning: agentServer.isRunning,
            isPaused: agentServer.isPaused,
            isBusy: agentServer.isBusy,
            errorMessage: agentServer.errorMessage
        )
    }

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

    private static let libraryAccessID = "library-access"

    private var hasUnsavedPortDraft: Bool {
        portDraft.trimmingCharacters(in: .whitespacesAndNewlines) != String(agentServer.port)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()

            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let errorMessage = agentServer.errorMessage,
                           !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            errorBanner(message: errorMessage)
                        }

                        libraryPermissionsSection.id(Self.libraryAccessID)
                        Divider()
                        DisclosureGroup(isExpanded: $showConnection) {
                            VStack(alignment: .leading, spacing: 12) {
                                AgentClientSetupView(store: store) {
                                    scroll.scrollTo(Self.libraryAccessID, anchor: .top)
                                    libraryAccessFocused = true
                                }
                                if agentServer.hasToken && !agentServer.revocationPending { tokenControls }
                            }.padding(.top, 8)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Connect an agent app").font(.headline)
                                Text("Codex, Claude Code, Cursor and other apps share one token.").font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Divider()
                        desktopSection
                        DisclosureGroup("Command Line") {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Use the same shared libraries and permissions from a shell. Install a link to this app’s helper in ~/.local/bin.")
                                Button("Install neonink") { installCLI() }
                                if let installFeedback { Text(installFeedback).foregroundStyle(.secondary) }
                                Text("Add ~/.local/bin to your PATH. To sign in, paste this line in Terminal, but don’t press Return yet. Choose Copy Token under Connect an agent app, then press Return in Terminal.")
                                AgentCommandText(command: AgentServicePresentation.signInCommand(port: agentServer.port, helper: "neonink"))
                                Text("Then check the connection and print the agent skill.")
                                AgentCommandText(command: "export NEON_INK_MCP_PORT=\(String(agentServer.port))\nneonink doctor\nneonink skill")
                                Text("Login saves a separate copy of the token in Keychain. Run neonink auth logout to remove it.")
                                    .foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                        }
                        Divider()
                        DisclosureGroup(isExpanded: $showAdvanced) {
                            VStack(spacing: 14) {
                                serverSection
                                activitySection
                            }.padding(.top, 8)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Advanced").font(.headline)
                                Text("Port, transport, launch at login and activity").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .onAppear {
            portDraft = String(agentServer.port)
            store.refreshMCPAccessState()
            agentServer.refreshLaunchAtLoginStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { agentServer.refreshLaunchAtLoginStatus() }
        }
        .onChange(of: store.libraries.map(\.id)) { _, ids in
            if let id = editingSharingLibrary?.id, !ids.contains(id) { editingSharingLibrary = nil }
        }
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
                "Update other clients with the new token. The Claude Desktop extension stays paired."
            )
        }
        .alert("Revoke Access Token?", isPresented: $isRevokeConfirmationPresented) {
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
        .alert("Reset sharing settings?", isPresented: $confirmResetSharing) {
            Button("Reset Sharing Settings", role: .destructive) {
                _ = store.resetAllMCPAccessGrants()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agent access is blocked because Neon Ink can’t read the saved permissions. Resetting clears permissions for every library. You can then share libraries again.")
        }
        .sheet(item: $editingSharingLibrary) { library in
            LibrarySharingSettingsView(store: store, library: library) {
                editingSharingLibrary = nil
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        let scope = store.agentSharingScope
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Agents").font(.title2.bold())
                HStack(spacing: 7) {
                    Circle().fill(toneColor(for: statusTone))
                        .frame(width: 8, height: 8).accessibilityHidden(true)
                    Text((["Server \(agentServer.statusText.lowercased())"] + [scope.label].compactMap { $0 }).joined(separator: " · ")).font(.headline)
                }
                Text(scope.detail)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if agentServer.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Updating MCP Server")
            }

            if agentServer.enabled {
                Button {
                    Task {
                        await agentServer.setPaused(!agentServer.isPaused)
                    }
                } label: {
                    Label(
                        agentServer.isPaused ? "Resume" : "Pause",
                        systemImage: agentServer.isPaused ? "play.fill" : "pause.fill"
                    )
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(agentServer.isBusy)
                .accessibilityLabel(agentServer.isPaused ? "Resume MCP Server" : "Pause MCP Server")
            }

            Toggle(
                "MCP Server",
                isOn: Binding(
                    get: { agentServer.enabled },
                    set: { newValue in
                        Task {
                            await agentServer.setEnabled(newValue)
                        }
                    }
                )
            )
            .toggleStyle(.switch)
            .labelsHidden()
            .disabled(agentServer.isBusy)
            .accessibilityLabel("Enable the local MCP server")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Error Banner

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text("MCP Server Needs Attention")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if agentServer.revocationPending {
                Button("Revoke Again") { Task { await agentServer.revokeToken() } }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .disabled(agentServer.isBusy)
            } else if agentServer.enabled && !agentServer.isPaused && !agentServer.isRunning {
                Button("Retry") {
                    Task {
                        await agentServer.setEnabled(true)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(agentServer.isBusy)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.38), lineWidth: 1)
        )
    }

    // MARK: - MCP Server

    private var serverSection: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("Streamable HTTP · MCP \(MCPServerConfiguration.protocolVersion)").font(.headline)

                // Endpoint row
                HStack(alignment: .center, spacing: 12) {
                    Text("Server URL")
                        .font(.subheadline)
                        .frame(width: 110, alignment: .leading)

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

                // Port row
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
                    if hasUnsavedPortDraft && portValidation.validPort == agentServer.port {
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

                // Launch at Login row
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
    }

    private var tokenControls: some View {
        DisclosureGroup("Replace or revoke access") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Replacing the token disconnects everyone using it. The Claude Desktop extension stays paired. Library access and Exa spending stay the same.")
                Button("Replace Token…") { isRotateConfirmationPresented = true }
                Text("Revoking access deletes the token, disconnects Claude Desktop and turns off the server for everyone.")
                Button("Revoke & Turn Off…", role: .destructive) { isRevokeConfirmationPresented = true }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        }
        .disabled(agentServer.isBusy)
    }

    // MARK: - Client Setup

    private var desktopSection: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 8) {
                if agentServer.desktopPaired {
                    Text("Claude Desktop").font(.headline)
                    if serving {
                        Text("Paired. Finish installing in Claude, then ask it to run list_libraries. Check the results against the permissions above.")
                    } else {
                        Text(agentServer.isPaused ? "Paired. Access is off until you resume the server." : "Paired. Access is off until you start the server.")
                    }
                    Text("If Claude asks you to reconnect, install the extension again. If Claude blocks installation, check with your administrator or disconnect here.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Reconnect…") { confirmDesktop = true }.disabled(checkingDesktop || desktopBlock != nil)
                        Button("Disconnect", role: .destructive) { Task { await agentServer.disconnectDesktop() } }
                    }
                } else {
                    Button("Connect Claude Desktop…") { confirmDesktop = true }
                        .disabled(checkingDesktop || desktopBlock != nil)
                }
                if agentServer.desktopCleanupNeeded && !agentServer.isBusy {
                    Text("Claude Desktop access is off. Unlock Keychain to remove the remaining credentials.")
                    Button("Retry Removal") { Task { await agentServer.disconnectDesktop() } }
                }
                if let desktopBlock {
                    Text(desktopBlock.localizedDescription).foregroundStyle(.secondary)
                } else if checkingDesktop {
                    Text("Checking Claude Desktop…").foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(agentServer.isBusy)
            .task(id: scenePhase) {
                let block = await ClaudeDesktop.availability(state: store.persistence.fileURL)
                guard !Task.isCancelled else { return }
                desktopBlock = block
                checkingDesktop = false
            }
            .sheet(isPresented: $confirmDesktop) { desktopConfirmation }
        }
    }

    private var desktopConfirmation: some View {
        let shared = store.agentReachableLibraries
        let start = !serving
        let action = agentServer.desktopPaired ? "Reconnect" : "Connect"
        return VStack(alignment: .leading, spacing: 14) {
            Text("\(action) Claude Desktop?").font(.headline)
            Text("All connected agents use the same library permissions. Claude will ask you to install the Neon Ink extension.")
            if let error = store.mcpAccessStoreErrorMessage {
                Text(error).foregroundStyle(.orange)
            } else if shared.isEmpty {
                Text("Nothing is shared now. Choose Manage beside a library after connecting.")
                if store.disconnectedSpendingCount > 0 { spendingNotice }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(shared) { library in
                            Text("\(library.displayName) · \(store.mcpGrantStatus(for: library.id).effectiveLevel.displayName)")
                            if store.allowsAgentSpending(in: library.id) {
                                Text("Exa spending on").font(.callout)
                            }
                            Text(library.rootPath).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 170)
                spendingNotice
            }
            if start { Text("Starting the server restores access for other connected agents too.") }
            HStack {
                Spacer()
                Button("Cancel") { confirmDesktop = false }.keyboardShortcut(.cancelAction)
                Button(start ? "Start Server and \(action)" : action) {
                    confirmDesktop = false
                    Task { await agentServer.connectDesktop(startServer: start) }
                }
                .disabled(agentServer.isBusy || store.mcpAccessStoreErrorMessage != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private var spendingNotice: some View {
        Text(store.agentSpendingNotice).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Per-Library Permissions

    private var libraryPermissionsSection: some View {
        return settingsCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    Text("Library access").font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($libraryAccessFocused)

                    Spacer(minLength: 8)

                    Button {
                        store.presentAddLibraryPanel()
                    } label: {
                        Label("Add Library…", systemImage: "folder.badge.plus")
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                Text("Every connected agent shares these permissions, including Claude Desktop. Turning a library off removes access for everyone. New libraries start private. Exa spending is a separate choice in Research.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let errorMessage = store.mcpAccessStoreErrorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Neon Ink couldn’t read your sharing settings")
                                .font(.caption.weight(.semibold))
                            Text("\(errorMessage) All libraries stay private.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        if store.canResetMCPAccessGrants {
                            Button("Reset Sharing Settings…") {
                                confirmResetSharing = true
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                    )
                }

                if store.libraries.isEmpty {
                    Text("Add a library to choose what to share.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if store.mcpAccessStoreErrorMessage == nil, let heading = AgentServicePresentation.savedAccessHeading(
                        enabled: agentServer.enabled, isPaused: agentServer.isPaused, serving: serving
                    ) {
                        Text(heading).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(store.libraries.enumerated()), id: \.element.id) { index, library in
                            if index > 0 {
                                Divider()
                            }
                            libraryPermissionRow(library)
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

    private func libraryPermissionRow(_ library: LibraryRecord) -> some View {
        let grantStatus = store.mcpGrantStatus(for: library.id)
        let isOffline = store.offlineLibraryIDs.contains(library.id)
        let badge = AgentServicePresentation.libraryStatusBadge(
            grantStatus: grantStatus,
            isOffline: isOffline,
            storeErrorMessage: store.mcpAccessStoreErrorMessage,
            serving: serving
        )

        let folderNote = AgentServicePresentation.folderNote(
            grantStatus: grantStatus, isOffline: isOffline, storeErrorMessage: store.mcpAccessStoreErrorMessage
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(library.displayName).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    if store.libraries.contains(where: { $0.id != library.id && $0.displayName == library.displayName }) {
                        Text(library.rootPath)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .help(library.rootPath)

                Spacer(minLength: 8)

                libraryBadgePill(badge)

                Button("Manage…") {
                    store.refreshMCPAccessState()
                    editingSharingLibrary = store.library(for: library.id) ?? library
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .accessibilityLabel("Manage Agent Access for \(library.displayName)")
            }
            if let folderNote {
                rowNote(folderNote, systemImage: "exclamationmark.triangle")
            }
            if store.allowsAgentSpending(in: library.id) {
                rowNote(AgentServicePresentation.researchNote(
                    folderUnavailable: folderNote != nil,
                    limitReached: store.agentSpendingLimitReached(in: library.id), serving: serving
                ), systemImage: "info.circle")
                Button("Review Research Access", action: openResearch)
                    .buttonStyle(.link)
                    .padding(.leading, 28)
                    .accessibilityLabel("Review Research Access for \(library.displayName)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func rowNote(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(.orange).frame(width: 18).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private func libraryBadgePill(_ badge: AgentServicePresentation.LibraryBadge) -> some View {
        let color: Color = {
            switch badge.tone {
            case .neutral: return .secondary
            case .active: return Color.accentColor
            case .warning: return .orange
            }
        }()

        return Text(badge.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(
                Capsule(style: .continuous)
                    .fill(color.opacity(badge.tone == .neutral ? 0.10 : 0.14))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(color.opacity(0.35), lineWidth: 0.75)
            )
    }

    // MARK: - Activity

    private var activitySection: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Activity")
                            .font(.headline)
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
                        .font(.caption)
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
                .frame(width: 108, alignment: .center)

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

    // MARK: - Helpers

    private func settingsCard(@ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }

    private func toneColor(for tone: AgentServicePresentation.StatusTone) -> Color {
        switch tone {
        case .running: return .green
        case .paused: return .orange
        case .busy: return Color.accentColor
        case .error: return .orange
        case .inactive: return .secondary
        }
    }

    private func httpStatusColor(for status: Int) -> Color {
        switch AgentActivityFormatting.statusCategory(for: status) {
        case .success: return .green
        case .clientError: return .orange
        case .serverError: return .red
        case .other: return .secondary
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

    private func installCLI() {
        installFeedback = CLIInstallation.install(app: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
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

enum CLIInstallation {
    /// The bundled helper, or nil when it’s missing or the app’s path won’t last.
    /// Disk images and translocated copies are read-only and disappear.
    static func helper(app: URL) -> URL? {
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let readOnly = try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly
        guard readOnly != true, !app.pathComponents.contains("AppTranslocation"),
              FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        return helper
    }

    static func install(app: URL, home: URL) -> String {
        let files = FileManager.default
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let directory = home.appendingPathComponent(".local/bin")
        let link = directory.appendingPathComponent("neonink")
        guard !app.path.hasPrefix("/Volumes/"), !app.pathComponents.contains("AppTranslocation"),
              files.isExecutableFile(atPath: helper.path) else {
            return "Move Neon Ink to Applications and open it there to install the command."
        }
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            if let previous = try? files.destinationOfSymbolicLink(atPath: link.path) {
                guard previous.hasSuffix("/Neon Ink.app/Contents/Helpers/neonink") || previous == helper.path else {
                    return "Another link already uses ~/.local/bin/neonink. Check its destination before installing."
                }
                if previous != helper.path {
                    let temporary = directory.appendingPathComponent(UUID().uuidString)
                    try files.createSymbolicLink(at: temporary, withDestinationURL: helper)
                    defer { try? files.removeItem(at: temporary) }
                    guard rename(temporary.path, link.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                }
            } else {
                try files.createSymbolicLink(at: link, withDestinationURL: helper)
            }
            return "Installed at ~/.local/bin/neonink."
        } catch {
            return "Couldn’t install neonink. Check write access and whether ~/.local/bin/neonink already exists."
        }
    }
}
