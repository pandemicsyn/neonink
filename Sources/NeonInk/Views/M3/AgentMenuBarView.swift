import AppKit
import NeonInkCore
import SwiftUI

struct AgentMenuBarLabel: View {
    let store: AppStore
    let coordinator: AppSceneCoordinator

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private var symbolName: String {
        let server = store.agentServer
        return AgentServicePresentation.menuBarSymbolName(
            enabled: server.enabled,
            isRunning: server.isRunning,
            isPaused: server.isPaused,
            isBusy: server.isBusy,
            errorMessage: server.errorMessage
        )
    }

    var body: some View {
        Label("Neon Ink Agents", systemImage: symbolName)
            .onAppear {
                coordinator.registerSceneActions(
                    openMainWindow: { openWindow(id: NeonInkSceneID.mainWindow) },
                    openSettings: { openSettings() }
                )
            }
    }
}

struct AgentMenuBarContent: View {
    let store: AppStore
    let coordinator: AppSceneCoordinator

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private var agentServer: AgentServerModel {
        store.agentServer
    }

    private var statusSummary: String {
        AgentServicePresentation.menuBarStatusSummary(
            statusText: agentServer.statusText,
            activeSubscriptions: agentServer.activeSubscriptions
        )
    }

    private var reviewInboxTitle: String {
        AgentServicePresentation.reviewInboxMenuTitle(
            pendingCount: store.reviewInboxCounts.needsReview
        )
    }

    var body: some View {
        Text(statusSummary)
        Text(agentServer.endpoint)

        if let errorMessage = agentServer.errorMessage,
           !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Error: \(errorMessage)")
        }

        Divider()

        Button("Open Reader") {
            openReaderWindow()
        }

        Button(reviewInboxTitle) {
            store.selectReviewInbox()
            openReaderWindow()
        }

        Button("Agent Settings…") {
            openAgentSettings()
        }

        Divider()

        Button("Copy Endpoint URL") {
            copyEndpointURL()
        }

        Button(agentServer.isPaused ? "Resume MCP Server" : "Pause MCP Server") {
            Task {
                await agentServer.setPaused(!agentServer.isPaused)
            }
        }
        .disabled(agentServer.isBusy)

        Divider()

        Button("Quit Neon Ink") {
            NSApp.terminate(nil)
        }
    }

    private func openReaderWindow() {
        coordinator.registerSceneActions(
            openMainWindow: { openWindow(id: NeonInkSceneID.mainWindow) },
            openSettings: { openSettings() }
        )
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: NeonInkSceneID.mainWindow)
    }

    private func openAgentSettings() {
        coordinator.registerSceneActions(
            openMainWindow: { openWindow(id: NeonInkSceneID.mainWindow) },
            openSettings: { openSettings() }
        )
        coordinator.selectedSettingsTab = .agents
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    private func copyEndpointURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(agentServer.endpoint, forType: .string)
        store.showBanner("Copied MCP endpoint URL.", kind: .info)
    }
}
