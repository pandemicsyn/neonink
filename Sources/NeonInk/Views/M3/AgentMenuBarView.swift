import AppKit
import NeonInkCore
import SwiftUI

struct AgentMenuBarLabel: View {
    let store: AppStore
    let coordinator: AppSceneCoordinator

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let server = store.agentServer
        let status = AgentServicePresentation.statusTone(
            enabled: server.enabled,
            isRunning: server.isRunning,
            isPaused: server.isPaused,
            isBusy: server.isBusy,
            errorMessage: server.errorMessage
        )
        let menu = AgentServicePresentation.MenuBar(status: status, update: store.availableUpdate)
        Image(nsImage: menu.icon.image)
            .accessibilityLabel(menu.accessibilityTitle)
            .help(menu.accessibilityTitle)
            .onAppear {
                coordinator.registerMainWindow { [openWindow] in
                    openWindow(id: NeonInkSceneID.mainWindow)
                }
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

        if let availableUpdate = store.availableUpdate {
            Button(availableUpdate.menuBarTitle) {
                store.openAvailableUpdate()
            }

            Divider()
        }

        Button("Open Reader") {
            openReaderWindow()
        }

        Button(reviewInboxTitle) {
            store.selectReviewInbox()
            openReaderWindow()
        }

        Button("Changes") {
            store.selectRecentlyChanged()
            openReaderWindow()
        }

        Button("Agent Settings…") {
            openAgentSettings()
        }

        Divider()

        Button("Copy Server URL") {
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
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: NeonInkSceneID.mainWindow)
    }

    private func openAgentSettings() {
        coordinator.selectedSettingsTab = .agents
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    private func copyEndpointURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(agentServer.endpoint, forType: .string)
        store.showBanner("Server URL copied.", kind: .info)
    }
}
