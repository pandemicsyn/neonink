import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI
import UniformTypeIdentifiers

struct AppearanceSettingsView: View {
    let store: AppearanceStore
    @State private var editorMode: ThemeEditorMode?
    @State private var pendingImport: PendingThemeImport?
    @State private var importErrorMessage: String?
    @State private var exportErrorMessage: String?
    @State private var themePendingDeletion: ThemeDefinition?

    var selectedTheme: ThemeDefinition {
        // A temporary preview can change the reader’s appearance without changing the selection.
        let side: ThemeAppearance = switch store.appearance.mode {
        case .system: store.systemColorScheme
        case .light: .light
        case .dark: .dark
        }
        return store.appearance.resolvedTheme(for: side)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AppIconPicker(theme: selectedTheme)
                    Divider()
                    ReaderLandscapeSettings(store: store)
                    Divider()
                    themeControls
                    themeGallery
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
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
                    store.banners.showBanner("Imported theme “\(finalTheme.name)”.", kind: .info)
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
            Text("Appearance").font(.title2.bold())

            Spacer(minLength: 12)

            if store.livePreviewOverride != nil {
                Button("Stop Preview") { store.endLivePreview() }
                    .keyboardShortcut(.cancelAction)
                    .help("Stop Preview (Esc)")
            }
            Picker(
                "Appearance Mode",
                selection: Binding(
                    get: { store.appearance.mode },
                    set: { store.setAppearanceMode($0) }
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
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var themeControls: some View {
        let theme = store.livePreviewOverride?.theme ?? selectedTheme
        let side = theme.appearance
        let extended = store.appearance.isExtendedPaletteEnabled(for: side)
        return HStack(spacing: 12) {
            Text("Themes").font(.headline).accessibilityAddTraits(.isHeader)
            Text(store.appliedThemeDescription).foregroundStyle(.secondary).lineLimit(1)
                .help(store.appliedThemeDescription)
            Spacer(minLength: 0)
            Toggle("Extended palette", isOn: Binding(
                get: { extended },
                set: { enabled in
                    store.setExtendedPalette(enabled, for: side)
                    if let preview = store.livePreviewOverride {
                        store.beginLivePreview(theme: preview.theme, useExtendedPalette: enabled)
                    }
                }
            ))
            .toggleStyle(.switch)
            .help("Use extra colors for headings and quotes in \(side.displayName) themes.")
            .accessibilityLabel("Extended palette for \(side.displayName) themes")
            Button("New Theme…", systemImage: "plus") {
                store.endLivePreview()
                editorMode = .createNew(from: theme, useExtendedPalette: extended)
            }
            Menu {
                Button("Import Theme…", systemImage: "square.and.arrow.down") { presentImportPanel() }
                Divider()
                Button("Reset to Default Pair") { store.resetAppearanceToDefaultPair() }
                    .help("Restore Paper for Light Mode, Midnight for Dark Mode, and System appearance.")
            } label: {
                Label("Manage Themes", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Import a theme or restore the defaults")
        }
        .controlSize(.small)
    }

    private var themeGallery: some View {
        let themes = ThemeAppearance.allCases.flatMap {
            ThemeCatalog.themes(for: $0, customThemes: store.appearance.customThemes)
        }
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 12)], spacing: 10) {
            ForEach(themes) { theme in
                let resolved = ThemeCatalog.resolveColors(for: theme)
                let useExtended = store.appearance.isExtendedPaletteEnabled(for: theme.appearance)
                let isCardPreviewing = store.livePreviewOverride?.theme.id == theme.id

                ThemePreviewCard(
                    theme: theme,
                    colors: resolved,
                    useExtendedPalette: useExtended,
                    isSelected: theme.id == selectedTheme.id,
                    isPreviewing: isCardPreviewing,
                    onSelect: {
                        store.selectTheme(id: theme.id, for: theme.appearance)
                    },
                    onPreview: {
                        if isCardPreviewing {
                            store.endLivePreview()
                        } else {
                            store.beginLivePreview(theme: theme, useExtendedPalette: useExtended)
                        }
                    },
                    onEdit: {
                        store.endLivePreview()
                        editorMode = .edit(theme: theme, useExtendedPalette: useExtended)
                    },
                    onDuplicate: {
                        let copy = store.duplicateTheme(theme)
                        store.banners.showBanner("Duplicated “\(theme.name)” as “\(copy.name)”.", kind: .info)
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

    private func presentImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Theme"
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
            importErrorMessage = "Couldn’t import “\(url.lastPathComponent)”. \(error.localizedDescription)"
        case .success(let preview):
            pendingImport = PendingThemeImport(preview: preview)
        }
    }

    private func exportTheme(_ theme: ThemeDefinition) {
        let panel = NSSavePanel()
        panel.title = "Export Theme"
        let legacy = NSButton(checkboxWithTitle: "Legacy export (v1) without landscape colors", target: nil, action: nil)
        if theme.landscape != nil {
            legacy.sizeToFit()
            panel.accessoryView = legacy
        }
        panel.prompt = "Export"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(fileSlug(for: theme.name)).neonink-theme.json"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try ThemeJSONCodec.exportJSON(theme: theme, legacy: legacy.state == .on)
            try data.write(to: url, options: .atomic)
            store.banners.showBanner("Exported “\(theme.name)” to \(url.lastPathComponent).", kind: .info)
        } catch {
            exportErrorMessage = "Could not export “\(theme.name)”: \(error.localizedDescription)"
        }
    }

    private func allExistingThemeNames() -> [String] {
        ThemeCatalog.builtInThemes.map(\.name) + store.appearance.customThemes.map(\.name)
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

enum ThemeImportNameNotice {
    case collision, renamed

    static func notice(name: String, existing: [String], wasDuplicate: Bool) -> Self? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, existing.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == trimmed.lowercased()
        }) {
            return .collision
        }
        return wasDuplicate ? .renamed : nil
    }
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

    private var previewDisplayTheme: ThemeDefinition {
        ThemeDefinition(
            id: preview.theme.id,
            name: trimmedName.isEmpty ? preview.theme.name : trimmedName,
            appearance: preview.theme.appearance,
            group: .custom,
            basePaletteID: preview.theme.basePaletteID,
            overrides: preview.theme.overrides,
            landscape: preview.theme.landscape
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
                .frame(width: 180)
                .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Theme Name")
                            .font(.subheadline.weight(.medium))
                        TextField("Theme name", text: $themeName)
                            .textFieldStyle(.roundedBorder)
                    }

                    switch ThemeImportNameNotice.notice(name: trimmedName, existing: existingThemeNames, wasDuplicate: preview.hasDuplicateName) {
                    case .collision:
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 1)
                            Text("There’s already a theme called “\(trimmedName)”. You can choose a different name.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    case .renamed:
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(Color.accentColor)
                                .padding(.top, 1)
                            Text("A theme named “\(preview.theme.name)” already exists. Renamed to “\(preview.suggestedName)” — you can edit it above.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    case nil:
                        EmptyView()
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Base palette: \(baseName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Custom color overrides: \(preview.theme.customColorCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if preview.theme.landscape != nil {
                ReaderLandscapePreview(theme: preview.theme)
                    .frame(height: 110)
                    .background(preview.resolvedColors.readerBackground.swiftUIColor)
                    .clipShape(.rect(cornerRadius: 10))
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
