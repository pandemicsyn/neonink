import NeonInkCore
import SwiftUI

struct NeonInkSettingsView: View {
    let store: AppStore
    @Bindable var coordinator: AppSceneCoordinator

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        TabView(selection: $coordinator.selectedSettingsTab) {
            Tab(
                NeonInkSettingsTab.appearance.title,
                systemImage: NeonInkSettingsTab.appearance.systemImage,
                value: NeonInkSettingsTab.appearance
            ) {
                AppearanceSettingsView(store: store, showsDoneButton: false)
            }

            Tab(
                NeonInkSettingsTab.agents.title,
                systemImage: NeonInkSettingsTab.agents.systemImage,
                value: NeonInkSettingsTab.agents
            ) {
                AgentSettingsView(store: store)
            }
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 640, idealHeight: 740)
        .preferredColorScheme(store.preferredSwiftUIColorScheme)
        .onAppear {
            coordinator.registerSceneActions(
                openMainWindow: { openWindow(id: NeonInkSceneID.mainWindow) },
                openSettings: { openSettings() }
            )
        }
        .onChange(of: coordinator.selectedSettingsTab) { _, newTab in
            if newTab != .appearance {
                store.endLivePreview()
            }
        }
        .onDisappear {
            store.endLivePreview()
        }
    }
}
