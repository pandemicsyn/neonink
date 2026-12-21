import AppKit
import NeonInkCore
import SwiftUI
import UniformTypeIdentifiers

struct AppearanceSettingsView: View {
    let store: AppStore
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey) private var runsPreviewScripts = HTMLPreviewPreferences.defaultJavaScriptEnabled

    @State private var editorMode: ThemeEditorMode?
    @State private var pendingImport: PendingThemeImport?
    @State private var importErrorMessage: String?
    @State private var exportErrorMessage: String?
    @State private var themePendingDeletion: ThemeDefinition?
    @State private var sendsCrashReports = CrashReporting.isEnabled

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    appearanceModeSection
                    AppIconPicker()

                    if let preview = store.livePreviewOverride {
                        livePreviewBanner(preview: preview)
                    }

                    // Both Light Mode and Dark Mode rows are ALWAYS visible in every mode
                    themeRowSection(for: .light)
                    themeRowSection(for: .dark)

                    Divider()
                        .padding(.vertical, 2)

                    readingTypographySection

                    Divider()
                        .padding(.vertical, 2)

                    preferenceRow(
                        title: "Run JavaScript in HTML Previews",
                        detail: "Run interactive charts and controls when you open a report or it changes. Network access stays blocked. Opening a report never approves it.",
                        isOn: $runsPreviewScripts
                    )
                    .accessibilityIdentifier("settings.htmlPreview.javaScriptEnabled")

                    Divider()
                        .padding(.vertical, 2)

                    preferenceRow(
                        title: "Send Crash Reports",
                        detail: "Share crashes, errors and render timings with the developer through Sentry. Reports leave out document text and error details, and hide your home folder in file paths.",
                        isOn: $sendsCrashReports
                    )
                    .onChange(of: sendsCrashReports) { _, enabled in
                        CrashReporting.setEnabled(enabled)
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 740, idealWidth: 820, minHeight: 640, idealHeight: 740)
        .sheet(item: $editorMode) { mode in
            ThemeEditorSheet(store: store, mode: mode)
        }
        .sheet(item: $pendingImport) { pending in
            ThemeImportPreviewSheet(
                preview: pending.preview,
                useExtendedPalette: store.appearance.isExtendedPaletteEnabled(for: pending.preview.theme.appearance),
                existingThemeNames: allExistingThemeNames(),
                onSave: { finalTheme in
                    store.saveCustomTheme(finalTheme, selectImmediately: true)
                    store.showBanner("Imported theme “\(finalTheme.name)”.", kind: .info)
                    pendingImport = nil
                },
                onCancel: {
                    pendingImport = nil
                }
            )
        }
        .alert(
            "Unable to Import Theme",
            isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                importErrorMessage = nil
            }
        } message: {
            Text(importErrorMessage ?? "The selected theme file could not be imported.")
        }
        .alert(
            "Unable to Export Theme",
            isPresented: Binding(
                get: { exportErrorMessage != nil },
                set: { if !$0 { exportErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                exportErrorMessage = nil
            }
        } message: {
            Text(exportErrorMessage ?? "The theme could not be exported.")
        }
        .alert(
            "Delete Custom Theme?",
            isPresented: Binding(
                get: { themePendingDeletion != nil },
                set: { if !$0 { themePendingDeletion = nil } }
            ),
            presenting: themePendingDeletion
        ) { theme in
            Button("Delete", role: .destructive) {
                if store.livePreviewOverride?.theme.id == theme.id {
                    store.endLivePreview()
                }
                store.deleteCustomTheme(id: theme.id)
                themePendingDeletion = nil
            }
            Button("Cancel", role: .cancel) {
                themePendingDeletion = nil
            }
        } message: { theme in
            Text("“\(theme.name)” will be permanently removed. If it is currently selected, Neon Ink will fall back to the default theme.")
        }
        .onAppear { store.isAppearanceSettingsVisible = true }
        .onDisappear {
            store.isAppearanceSettingsVisible = false
            store.endLivePreview()
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Settings")
                    .font(.title2.weight(.semibold))
                Text("Choose themes, adjust reading and HTML previews, and manage crash reports.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Button("Reset to Default Pair") {
                store.resetAppearanceToDefaultPair()
            }
            .help("Restore Paper for Light Mode, Midnight for Dark Mode, and System appearance.")

            Button {
                presentImportPanel()
            } label: {
                Label("Import Theme…", systemImage: "square.and.arrow.down")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func preferenceRow(title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityHint(detail)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Appearance Mode

    private var appearanceModeSection: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Appearance Mode")
                    .font(.headline)
                Text("Default is System. Both Light and Dark theme rows stay configurable below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Picker(
                "Appearance Mode",
                selection: Binding(
                    get: { store.appearance.mode },
                    set: { mode in
                        store.endLivePreview()
                        store.setAppearanceMode(mode)
                    }
                )
            ) {
                ForEach(AppearanceMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)
            .accessibilityLabel("Appearance Mode")
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func livePreviewBanner(preview: ResolvedThemeSnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.fill")
                .foregroundStyle(Color.accentColor)
            Text("Previewing “\(preview.theme.name)” (\(preview.theme.appearance.displayName)) on the open note.")
                .font(.subheadline)
            Spacer()
            Button("Stop Preview") {
                store.endLivePreview()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Theme Row Section (Light / Dark)

    private func themeRowSection(for rowAppearance: ThemeAppearance) -> some View {
        let isActiveRow = store.effectiveAppearance == rowAppearance
        let selectedTheme = store.appearance.resolvedTheme(for: rowAppearance)
        let useExtended = store.appearance.isExtendedPaletteEnabled(for: rowAppearance)
        let isRowPreviewing = store.livePreviewOverride?.theme.appearance == rowAppearance

        let allThemes = ThemeCatalog.themes(for: rowAppearance, customThemes: store.appearance.customThemes)
        let defaultThemes = allThemes.filter { $0.group == .defaultTheme }
        let builtInThemes = allThemes.filter { $0.group == .builtIn }
        let customThemes = allThemes.filter { $0.group == .custom }

        let groups: [(id: String, title: String, themes: [ThemeDefinition])] = [
            ("default", "Default", defaultThemes),
            ("builtin", "Built-in", builtInThemes),
            ("custom", "Custom", customThemes)
        ].filter { !$0.themes.isEmpty }

        return VStack(alignment: .leading, spacing: 12) {
            // Row header
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: rowAppearance == .light ? "sun.max.fill" : "moon.stars.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(rowAppearance == .light ? .orange : .indigo)

                    Text(rowAppearance == .light ? "Light Mode" : "Dark Mode")
                        .font(.headline)

                    if isActiveRow {
                        Label("Active", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.green.opacity(0.14))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.green.opacity(0.35), lineWidth: 0.75)
                            )
                    }
                }

                Spacer(minLength: 8)

                Button {
                    toggleRowPreview(for: rowAppearance, selectedTheme: selectedTheme, useExtended: useExtended)
                } label: {
                    Label(
                        isRowPreviewing ? "Stop Preview" : "Preview on Open Note",
                        systemImage: isRowPreviewing ? "eye.slash.fill" : "eye"
                    )
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(isRowPreviewing ? Color.accentColor : nil)

                Toggle(
                    "Use extended palette",
                    isOn: Binding(
                        get: { store.appearance.isExtendedPaletteEnabled(for: rowAppearance) },
                        set: { newValue in
                            store.setExtendedPalette(newValue, for: rowAppearance)
                            if let preview = store.livePreviewOverride,
                               preview.theme.appearance == rowAppearance {
                                store.beginLivePreview(theme: preview.theme, useExtendedPalette: newValue)
                            }
                        }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)

                Button {
                    editorMode = .createNew(from: selectedTheme, useExtendedPalette: useExtended)
                } label: {
                    Label("New", systemImage: "plus")
                }
                .controlSize(.small)
                .help("Create a new custom \(rowAppearance.displayName.lowercased()) theme starting from \(selectedTheme.name)")
            }

            // Horizontally scrolling theme cards grouped by Default, Built-in, Custom
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Divider()
                                .frame(height: 126)
                                .padding(.top, 16)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.title.uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .tracking(0.6)
                                .padding(.leading, 4)

                            HStack(spacing: 12) {
                                ForEach(group.themes) { theme in
                                    let resolved = ThemeCatalog.resolveColors(for: theme)
                                    let isCardPreviewing = store.livePreviewOverride?.theme.id == theme.id

                                    ThemePreviewCard(
                                        theme: theme,
                                        colors: resolved,
                                        useExtendedPalette: useExtended,
                                        isSelected: theme.id == selectedTheme.id,
                                        isPreviewing: isCardPreviewing,
                                        onSelect: {
                                            store.selectTheme(id: theme.id, for: rowAppearance)
                                            if let preview = store.livePreviewOverride,
                                               preview.theme.appearance == rowAppearance {
                                                store.beginLivePreview(theme: theme, useExtendedPalette: useExtended)
                                            }
                                        },
                                        onPreview: {
                                            if isCardPreviewing {
                                                store.endLivePreview()
                                            } else {
                                                store.beginLivePreview(theme: theme, useExtendedPalette: useExtended)
                                            }
                                        },
                                        onEdit: {
                                            editorMode = .edit(theme: theme, useExtendedPalette: useExtended)
                                        },
                                        onDuplicate: {
                                            let copy = store.duplicateTheme(theme)
                                            store.showBanner("Duplicated “\(theme.name)” as “\(copy.name)”.", kind: .info)
                                        },
                                        onExport: {
                                            exportTheme(theme)
                                        },
                                        onDelete: theme.isBuiltIn ? nil : {
                                            themePendingDeletion = theme
                                        }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isActiveRow ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Reading Typography Section

    private var readingTypographySection: some View {
        let typography = store.appearance.typography

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Reading Typography")
                    .font(.headline)
                Text("Independent from theme colors. Switching palettes preserves your typography and reading position.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 14) {
                // Typeface
                HStack(spacing: 16) {
                    Text("Typeface")
                        .font(.subheadline)
                        .frame(width: 155, alignment: .leading)

                    Picker(
                        "Typeface",
                        selection: Binding(
                            get: { store.appearance.typography.typeface },
                            set: { newTypeface in
                                store.updateTypography { $0.typeface = newTypeface }
                            }
                        )
                    ) {
                        ForEach(ReadingTypeface.allCases) { typeface in
                            Text(typeface.displayName).tag(typeface)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240, alignment: .leading)

                    Spacer()
                }

                Divider()

                // Text Size
                HStack(spacing: 16) {
                    Text("Text Size")
                        .font(.subheadline)
                        .frame(width: 155, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { typography.fontSize },
                            set: { newSize in
                                store.updateTypography { $0.fontSize = newSize }
                            }
                        ),
                        in: 13...24,
                        step: 1
                    )

                    Text("\(Int(typography.fontSize.rounded())) pt")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .trailing)
                }

                // Line Spacing
                HStack(spacing: 16) {
                    Text("Line Spacing")
                        .font(.subheadline)
                        .frame(width: 155, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { typography.lineSpacingMultiple },
                            set: { newSpacing in
                                store.updateTypography { $0.lineSpacingMultiple = newSpacing }
                            }
                        ),
                        in: 1.2...2.0,
                        step: 0.05
                    )

                    Text(formattedLineSpacing(typography.lineSpacingMultiple))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .trailing)
                }

                Picker("Reading width", selection: Binding(
                    get: { typography.measure },
                    set: { mode in store.updateTypography { $0.measure = mode } }
                )) {
                    Text("Comfortable").tag(ReadingMeasure.comfortable)
                    Text("Custom").tag(ReadingMeasure.custom)
                }.pickerStyle(.segmented)
                if typography.measure == .comfortable {
                    Text("About 70 characters per line. Images, code and wide tables can use more space.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 16) {
                        Text("Reading Column Width")
                            .font(.subheadline)
                            .frame(width: 155, alignment: .leading)

                        Slider(
                            value: Binding(
                                get: { typography.columnWidth },
                                set: { newWidth in
                                    store.updateTypography { $0.columnWidth = newWidth }
                                }
                            ),
                            in: 560...960,
                            step: 20
                        )

                        Text("\(Int(typography.columnWidth.rounded())) pt")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .trailing)
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }

    // MARK: - Actions & Import / Export

    private func toggleRowPreview(
        for rowAppearance: ThemeAppearance,
        selectedTheme: ThemeDefinition,
        useExtended: Bool
    ) {
        if store.livePreviewOverride?.theme.appearance == rowAppearance {
            store.endLivePreview()
        } else {
            store.beginLivePreview(theme: selectedTheme, useExtendedPalette: useExtended)
        }
    }

    private func presentImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Theme JSON"
        panel.prompt = "Import"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            importErrorMessage = "Could not read “\(url.lastPathComponent)”: \(error.localizedDescription)"
            return
        }

        let result = ThemeJSONCodec.validateAndPreview(
            data: data,
            existingCustomThemes: store.appearance.customThemes
        )

        switch result {
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        case .success(let preview):
            pendingImport = PendingThemeImport(preview: preview)
        }
    }

    private func exportTheme(_ theme: ThemeDefinition) {
        let panel = NSSavePanel()
        panel.title = "Export Theme"
        panel.prompt = "Export"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(fileSlug(for: theme.name)).neonink-theme.json"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try ThemeJSONCodec.exportJSON(theme: theme)
            try data.write(to: url, options: .atomic)
            store.showBanner("Exported “\(theme.name)” to \(url.lastPathComponent).", kind: .info)
        } catch {
            exportErrorMessage = "Could not export “\(theme.name)”: \(error.localizedDescription)"
        }
    }

    private func allExistingThemeNames() -> [String] {
        ThemeCatalog.builtInThemes.map(\.name) + store.appearance.customThemes.map(\.name)
    }

    private func formattedLineSpacing(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if abs((rounded * 10).rounded() - rounded * 10) < 0.001 {
            return String(format: "%.1f×", rounded)
        }
        return String(format: "%.2f×", rounded)
    }

    private func fileSlug(for name: String) -> String {
        let mapped = name.lowercased().map { char -> Character in
            (char.isLetter || char.isNumber) ? char : "-"
        }
        let collapsed = String(mapped)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "theme" : collapsed
    }
}

// MARK: - Import Theme Preview Sheet

private struct PendingThemeImport: Identifiable {
    let id = UUID()
    let preview: ThemeImportPreview
}

private struct ThemeImportPreviewSheet: View {
    let preview: ThemeImportPreview
    let existingThemeNames: [String]
    let onSave: (ThemeDefinition) -> Void
    let onCancel: () -> Void

    @State private var themeName: String
    @State private var inspectExtendedPalette: Bool

    init(
        preview: ThemeImportPreview,
        useExtendedPalette: Bool,
        existingThemeNames: [String],
        onSave: @escaping (ThemeDefinition) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.preview = preview
        self.existingThemeNames = existingThemeNames
        self.onSave = onSave
        self.onCancel = onCancel
        _themeName = State(initialValue: preview.hasDuplicateName ? preview.suggestedName : preview.theme.name)
        _inspectExtendedPalette = State(initialValue: useExtendedPalette)
    }

    private var trimmedName: String {
        themeName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentNameCollides: Bool {
        let lowered = trimmedName.lowercased()
        guard !lowered.isEmpty else { return false }
        return existingThemeNames.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowered
        }
    }

    private var previewDisplayTheme: ThemeDefinition {
        ThemeDefinition(
            id: preview.theme.id,
            name: trimmedName.isEmpty ? preview.theme.name : trimmedName,
            appearance: preview.theme.appearance,
            group: .custom,
            basePaletteID: preview.theme.basePaletteID,
            overrides: preview.theme.overrides
        )
    }

    var body: some View {
        let baseName = ThemeCatalog.builtInTheme(id: preview.theme.basePaletteID)?.name ?? preview.theme.basePaletteID

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("Import Theme")
                    .font(.title3.weight(.semibold))

                Label(
                    preview.theme.appearance.displayName,
                    systemImage: preview.theme.appearance == .light ? "sun.max.fill" : "moon.stars.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )

                Spacer()

                Toggle("Extended palette", isOn: $inspectExtendedPalette)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            // Card preview + summary metadata
            HStack(alignment: .top, spacing: 18) {
                ThemePreviewCard(
                    theme: previewDisplayTheme,
                    colors: preview.resolvedColors,
                    useExtendedPalette: inspectExtendedPalette,
                    isSelected: true,
                    isPreviewing: false,
                    onSelect: {},
                    onPreview: {},
                    onEdit: {},
                    onDuplicate: {},
                    onExport: {},
                    onDelete: nil
                )
                .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Theme Name")
                            .font(.subheadline.weight(.medium))
                        TextField("Theme name", text: $themeName)
                            .textFieldStyle(.roundedBorder)
                    }

                    if preview.hasDuplicateName {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(Color.accentColor)
                                .padding(.top, 1)
                            Text("A theme named “\(preview.theme.name)” already exists. Renamed to “\(preview.suggestedName)” — you can edit it above.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if currentNameCollides {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text("“\(trimmedName)” matches an existing theme name. Consider choosing a unique name.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Base palette: \(baseName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Custom color overrides: \(preview.theme.overrides.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Contrast warnings if any
            if preview.contrastReport.hasWarnings {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Low Contrast Warning")
                            .font(.subheadline.weight(.semibold))
                    }

                    ForEach(preview.contrastReport.issues) { issue in
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text(issue.label)
                                .font(.caption)
                            Spacer()
                            Text(
                                String(
                                    format: "%.1f:1 (recommend ≥ %.1f:1)",
                                    issue.ratio,
                                    issue.minimumRecommended
                                )
                            )
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
                )
            }

            Divider()

            HStack {
                Spacer()

                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button("Save Theme") {
                    var finalTheme = preview.theme
                    finalTheme.name = trimmedName
                    finalTheme.group = .custom
                    onSave(finalTheme)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
