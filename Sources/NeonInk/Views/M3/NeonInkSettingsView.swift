import NeonInkCore
import SwiftUI

struct NeonInkSettingsView: View {
    let store: AppStore
    @Bindable var coordinator: AppSceneCoordinator

    @Environment(\.openWindow) private var openWindow
    @State private var query = ""

    private var sections: [NeonInkSettingsTab] {
        NeonInkSettingsTab.allCases.filter { $0.matches(query) }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search settings", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            guard let first = sections.first else { return }
                            coordinator.selectedSettingsTab = first
                            query = ""
                        }
                    if !query.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                            .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                    }
                }
                .padding(7)
                .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
                .padding(.horizontal, 12).padding(.top, 16)

                List(sections, id: \.self, selection: $coordinator.selectedSettingsTab) { section in
                    Label(section.title, systemImage: section.systemImage)
                        .padding(.vertical, 3)
                        .tag(section)
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .overlay(alignment: .top) {
                    if sections.isEmpty {
                        Text("No settings found. Try another word.").foregroundStyle(.secondary).padding(.top, 16)
                    }
                }
            }
            .frame(width: 195)
            .background(.bar)
            Divider()
            detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 840, idealWidth: 936, minHeight: 560, idealHeight: 660)
        .preferredColorScheme(store.preferredSwiftUIColorScheme)
        .onAppear {
            coordinator.registerMainWindow { [openWindow] in
                openWindow(id: NeonInkSceneID.mainWindow)
            }
        }
        .onChange(of: coordinator.selectedSettingsTab) { _, newTab in
            query = ""
            if newTab != .appearance { store.themes.endLivePreview() }
        }
        .onDisappear {
            query = ""
            store.themes.endLivePreview()
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch coordinator.selectedSettingsTab {
        case .reading:
            ReadingSettingsView(store: store.themes) { coordinator.selectedSettingsTab = .appearance }
        case .appearance:
            AppearanceSettingsView(store: store.themes)
        case .privacy:
            PrivacySettingsView()
        case .research:
            ResearchSettingsView(store: store)
        case .usage:
            UsageSettingsView(history: store.usage)
        case .suggestions:
            SuggestionSettingsView(store: store)
        case .agents:
            AgentSettingsView(store: store) { coordinator.selectedSettingsTab = .research }
        }
    }
}

private struct PrivacySettingsView: View {
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey)
    private var runsPreviewScripts = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var sharesDiagnostics = CrashReporting.isEnabled

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Privacy").font(.title2.bold())
                setting("HTML files", title: "Run JavaScript in all HTML files",
                        detail: "Scripts can run when a file opens or changes, including earlier revisions in comparisons. Network access stays blocked. Opening a file never approves a revision.",
                        isOn: $runsPreviewScripts, id: "settings.htmlPreview.javaScriptEnabled")
                setting("Diagnostics", title: "Share diagnostics",
                        detail: "Send crash reports, errors and display times to the developer through Sentry. Reports leave out document text and error details and hide your home folder in file paths.",
                        isOn: $sharesDiagnostics, id: "settings.shareDiagnostics")
                    .onChange(of: sharesDiagnostics) { _, enabled in CrashReporting.setEnabled(enabled) }
            }.padding(24)
        }
    }

    private func setting(_ section: String, title: String, detail: String, isOn: Binding<Bool>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(section).font(.headline).accessibilityAddTraits(.isHeader)
            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).fontWeight(.medium)
                    Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).accessibilityLabel(title).accessibilityHint(detail)
            .accessibilityIdentifier(id)
            .padding(16)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
    }
}
