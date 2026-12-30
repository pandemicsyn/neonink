import NeonInkCore
import NeonInkMCP
import SwiftUI

struct AgentSettingsView: View {
    let store: AppStore
    @State private var panel: Panel?
    @State private var editingSharingLibrary: LibraryRecord?
    @State private var confirmResetSharing = false
    @AccessibilityFocusState private var libraryAccessFocused: Bool

    private enum Panel: Hashable, Identifiable {
        case app(AgentApp), server, activity, commandLine
        var id: Self { self }
    }

    private var server: AgentServerModel { store.agentServer }
    private static let libraryAccessID = "library-access"

    var body: some View {
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: 0) {
                topBar.padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let message = server.errorMessage, !message.isEmpty {
                            errorBanner(message: message)
                        }
                        apps
                        libraryPermissionsSection.id(Self.libraryAccessID)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 8)
                }
                HStack {
                    Spacer()
                    Button("Command Line…") { panel = .commandLine }
                    Button("Activity…") { panel = .activity }
                    Button("Server Settings…") { panel = .server }
                }
                .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 18)
            }
            .sheet(item: $panel) { panel in
                switch panel {
                case .app(.claudeDesktop):
                    ClaudeDesktopSetupView(store: store)
                case .app(let app):
                    AgentClientSetupView(store: store, app: app) {
                        self.panel = nil
                        scroll.scrollTo(Self.libraryAccessID, anchor: .top)
                        libraryAccessFocused = true
                    }
                case .server:
                    AgentServerSettingsView(agentServer: server)
                case .activity:
                    AgentActivityView(agentServer: server)
                case .commandLine:
                    AgentCommandLineView(store: store)
                }
            }
        }
        .onAppear { store.refreshMCPAccessState() }
        .onChange(of: store.personalLibraries.map(\.id)) { _, ids in
            if let id = editingSharingLibrary?.id, !ids.contains(id) { editingSharingLibrary = nil }
        }
        .alert("Reset sharing settings?", isPresented: $confirmResetSharing) {
            Button("Reset Sharing Settings", role: .destructive) {
                _ = store.resetAllMCPAccessGrants()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears permissions for every library. You can then choose what to share again.")
        }
        .sheet(item: $editingSharingLibrary) { library in
            LibrarySharingSettingsView(store: store, library: library) { editingSharingLibrary = nil }
        }
    }

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Agents").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 8, height: 8).accessibilityHidden(true)
                let status = "Server \(server.statusText.lowercased())"
                Text([status, store.agentSharingScope.label].compactMap { $0 }.joined(separator: " · "))
                    .fontWeight(.medium)
                Spacer()
                if server.isBusy {
                    ProgressView().controlSize(.small).accessibilityLabel("Updating the server")
                } else if server.isServing {
                    Button("Pause", systemImage: "pause.fill") { Task { await server.setPaused(true) } }
                        .help("Pause access for all apps until you resume or reopen Neon Ink.")
                        .accessibilityLabel("Pause agent access")
                } else if server.isPaused {
                    Button("Turn Off") { Task { await server.setEnabled(false) } }
                    Button("Resume", systemImage: "play.fill") { Task { await server.setPaused(false) } }
                        .accessibilityLabel("Resume agent access")
                } else if !server.enabled && !server.revocationPending {
                    Button("Turn On") { Task { await server.setEnabled(true) } }
                        .accessibilityLabel("Turn on the agent server")
                }
            }
            if server.isPaused {
                Text("Access resumes when you reopen Neon Ink. Turn the server off to keep it off.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var statusColor: Color {
        switch AgentServicePresentation.statusTone(
            enabled: server.enabled, isRunning: server.isRunning, isPaused: server.isPaused,
            isBusy: server.isBusy, errorMessage: server.errorMessage
        ) {
        case .running: .green
        case .busy: .accentColor
        case .error, .paused: .orange
        case .inactive: .secondary
        }
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if server.revocationPending {
                Button("Revoke Again") { Task { await server.revokeToken() } }
            } else if server.enabled && !server.isPaused && !server.isRunning {
                Button("Retry") { Task { await server.setEnabled(true) } }
            } else if server.desktopCleanupNeeded {
                Button("Retry Removal") { Task { await server.disconnectDesktop() } }
            }
        }
        .disabled(server.isBusy)
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Apps").font(.headline).accessibilityAddTraits(.isHeader)
            group {
                ForEach(AgentApp.allCases) { app in
                    if app != AgentApp.allCases.first { Divider() }
                    HStack(spacing: 10) {
                        AgentAppIcon(app: app)
                        Text(app.name).fontWeight(.medium)
                        if app == .codex {
                            Text("Mac app and CLI").foregroundStyle(.secondary)
                        } else if app == .claudeDesktop && server.desktopPaired {
                            Text("Paired").foregroundStyle(.secondary)
                        }
                        Spacer()
                        let manage = app == .claudeDesktop && (server.desktopPaired || server.desktopCleanupNeeded)
                        Button(manage ? "Manage…" : "Set Up…") {
                            store.refreshMCPAccessState()
                            panel = .app(app)
                        }
                        .accessibilityLabel(manage ? "Manage \(app.name)" : "Set up \(app.name)")
                        .accessibilityIdentifier("settings.agents.\(app.rawValue)")
                    }
                    .frame(minHeight: 42)
                }
            }
        }
    }

    private var libraryPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Library access").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($libraryAccessFocused)
                Spacer()
                Button("Add Library…", systemImage: "folder.badge.plus") { store.presentAddLibraryPanel() }
                    .disabled(store.welcomeFlow.setupLibraryID != nil)
            }
            if let error = store.mcpAccessStoreErrorMessage {
                HStack {
                    Label("\(error) All libraries stay private.", systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                    if store.canResetMCPAccessGrants {
                        Button("Reset Sharing Settings…") { confirmResetSharing = true }
                    }
                }
            }
            if store.personalLibraries.isEmpty {
                Text("Add a library to choose what to share.").foregroundStyle(.secondary)
            } else {
                group {
                    ForEach(store.personalLibraries) { library in
                        if library.id != store.personalLibraries.first?.id { Divider() }
                        libraryPermissionRow(library)
                    }
                }
                if store.mcpAccessStoreErrorMessage == nil {
                    let saved = AgentServicePresentation.savedAccessHeading(
                        enabled: server.enabled, isPaused: server.isPaused, serving: server.isServing
                    )
                    Text(saved.map { "\($0), these permissions apply to all connected apps." }
                        ?? "All connected apps share these permissions. New libraries start private.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func libraryPermissionRow(_ library: LibraryRecord) -> some View {
        let grant = store.mcpGrantStatus(for: library.id)
        let offline = store.offlineLibraryIDs.contains(library.id)
        let error = store.mcpAccessStoreErrorMessage
        let badge = AgentServicePresentation.libraryStatusBadge(
            grantStatus: grant, isOffline: offline, storeErrorMessage: error, serving: server.isServing
        )
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(library.displayName).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                    if store.personalLibraries.contains(where: { $0.id != library.id && $0.displayName == library.displayName }) {
                        Text(library.rootPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }.help(library.rootPath)
                Spacer(minLength: 8)
                Text(badge.label)
                    .foregroundStyle(badge.tone == .warning ? Color.orange : Color.secondary)
                    .fixedSize()
                Button("Manage…") {
                    store.refreshMCPAccessState()
                    editingSharingLibrary = store.library(for: library.id)
                }
                .accessibilityLabel("Manage agent access for \(store.libraryLabel(for: library.id))")
            }
            .frame(minHeight: 29)
            if let note = AgentServicePresentation.folderNote(grantStatus: grant, isOffline: offline, storeErrorMessage: error) {
                Label(note, systemImage: "exclamationmark.triangle").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
    }

    private func group(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
    }
}

/// Keep the title and closing action in reach while long instructions or lists scroll.
struct AgentSheet<Content: View, Footer: View>: View {
    let title: String
    let app: AgentApp?
    let content: Content
    let footer: Footer

    init(title: String, app: AgentApp? = nil, footer: Footer = AgentSheetClose(), @ViewBuilder content: () -> Content) {
        self.title = title
        self.app = app
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let app { AgentAppIcon(app: app) }
                Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            }.padding(18)
            Divider()
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true).padding(18)
                ScrollView { content.padding(18) }
            }
            .frame(maxWidth: .infinity, maxHeight: 350, alignment: .topLeading)
            Divider()
            HStack { footer }.frame(maxWidth: .infinity, alignment: .trailing).padding(16)
        }
        .frame(width: 528)
    }
}

struct AgentSheetClose: View {
    var title = "Done"
    var beforeDismiss: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button(title) {
            beforeDismiss()
            dismiss()
        }.keyboardShortcut(.cancelAction)
    }
}
