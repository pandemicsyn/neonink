import NeonInkCore
import SwiftUI

/// Only show the actual grants, and distinguish current from saved access when
/// an app can start the server as part of setup.
struct AgentAccessSummary: View {
    let store: AppStore

    var body: some View {
        let shared = store.agentReachableLibraries
        if let error = store.mcpAccessStoreErrorMessage {
            Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if shared.isEmpty {
            Text("No libraries are shared. You can choose one under Library access.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(store.agentServer.isServing ? "Shared libraries" : "When the server starts")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(shared) { library in
                    HStack(alignment: .firstTextBaseline) {
                        Label(store.libraryLabel(for: library.id), systemImage: "folder")
                            .fixedSize(horizontal: false, vertical: true)
                            .help(library.rootPath)
                        Spacer()
                        Text(store.mcpGrantStatus(for: library.id).effectiveLevel.displayName)
                            .foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
        }
    }
}

struct ClaudeDesktopSetupView: View {
    let store: AppStore
    @Environment(\.scenePhase) private var phase
    @State private var checking = true
    @State private var block: AgentSetupAvailability.Block?
    private var server: AgentServerModel { store.agentServer }

    private var start: Bool { !server.isServing }

    @ViewBuilder
    private var actions: some View {
        if server.desktopPaired && !server.desktopCleanupNeeded {
            Button("Disconnect", role: .destructive) { Task { await server.disconnectDesktop() } }
                .disabled(server.isBusy)
        }
        Spacer()
        AgentSheetClose(title: server.desktopPaired || block != nil ? "Done" : "Cancel")
        if server.desktopCleanupNeeded {
            Button("Retry Removal") { Task { await server.disconnectDesktop() } }.disabled(server.isBusy)
        } else if block == nil {
            let action = server.desktopPaired ? "Reconnect" : "Connect"
            Button(start ? "Start Server and \(action)" : action) {
                Task { await server.connectDesktop(startServer: start) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(checking || server.isBusy || store.mcpAccessStoreErrorMessage != nil || server.revocationPending)
        }
    }

    var body: some View {
        AgentSheet(title: server.desktopPaired ? "Manage Claude Desktop" : "Set Up Claude Desktop",
                   app: .claudeDesktop, footer: actions) {
            VStack(alignment: .leading, spacing: 14) {
                if server.desktopCleanupNeeded {
                    Text("Claude Desktop access is off. Unlock Keychain to remove the remaining credentials.")
                } else {
                    if let block {
                        Text(block.localizedDescription)
                    } else if checking {
                        ProgressView("Checking Claude Desktop…").controlSize(.small)
                    } else if server.desktopPaired {
                        Text("Neon Ink is paired with Claude Desktop. If Claude can’t connect, choose Reconnect to reinstall the extension.")
                    } else {
                        Text("Claude will ask you to review and install the Neon Ink extension. It runs on this Mac.")
                    }
                    AgentAccessSummary(store: store)
                    if start && block == nil { Text("Starting the server restores access for all connected apps.") }
                }
                if let message = server.errorMessage {
                    Text(message).foregroundStyle(.orange)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: phase) {
            let result = await ClaudeDesktop.availability()
            guard !Task.isCancelled else { return }
            block = result
            checking = false
        }
    }
}
