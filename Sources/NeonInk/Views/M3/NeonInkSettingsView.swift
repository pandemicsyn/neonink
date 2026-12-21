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
                        Text("No matching settings").foregroundStyle(.secondary).padding(.top, 16)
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
            if newTab != .appearance { store.endLivePreview() }
        }
        .onDisappear {
            query = ""
            store.endLivePreview()
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch coordinator.selectedSettingsTab {
        case .general:
            VStack(alignment: .leading, spacing: 20) {
                Text("General").font(.title2.bold())
                AppIconPicker()
            }.padding(24)
        case .reading:
            ReadingSettingsView(store: store) { coordinator.selectedSettingsTab = .appearance }
        case .appearance:
            AppearanceSettingsView(store: store)
        case .privacy:
            PrivacySettingsView()
        case .agents:
            AgentSettingsView(store: store)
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
                Text("Privacy & Reports").font(.title2.bold())
                setting("HTML reports", title: "Run JavaScript in all reports",
                        detail: "Scripts can run when a report opens or changes, including earlier revisions in comparisons. Network access stays blocked. Opening a report never approves a revision.",
                        isOn: $runsPreviewScripts, id: "settings.htmlPreview.javaScriptEnabled")
                setting("Diagnostics", title: "Share diagnostics",
                        detail: "Crashes, errors and render timings go to the developer through Sentry. Reports omit document text and error details and hide your home folder in file paths.",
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
