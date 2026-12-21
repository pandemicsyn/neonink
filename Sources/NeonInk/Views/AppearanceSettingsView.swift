import AppKit
import NeonInkCore
import SwiftUI
import UniformTypeIdentifiers

struct AppearanceSettingsView: View {
    let store: AppStore
    @State private var editingSide: ThemeAppearance?
    @State private var editorMode: ThemeEditorMode?
    @State private var pendingImport: PendingThemeImport?
    @State private var importErrorMessage: String?
    @State private var exportErrorMessage: String?
    @State private var themePendingDeletion: ThemeDefinition?

    private var side: ThemeAppearance { editingSide ?? store.effectiveAppearance }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                appearanceModeSection
                Picker("Choose a theme for", selection: Binding(
                    get: { side }, set: { selection in
                        store.endLivePreview()
                        editingSide = selection
                    }
                )) {
                    ForEach(ThemeAppearance.allCases, id: \.self) { appearance in
                        Text("\(appearance.displayName) · \(store.appearance.resolvedTheme(for: appearance).name)")
                            .tag(appearance)
                    }
                }.pickerStyle(.segmented).labelsHidden()
            }.padding(20)
            themeRowSection(for: side)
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
                    store.endLivePreview()
                    editingSide = finalTheme.appearance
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
            Text("Appearance").font(.title2.bold())

            Spacer(minLength: 12)

            Button("Reset to Default Pair") {
                editingSide = nil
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

    private var appearanceModeSection: some View {
        HStack(spacing: 12) {
            Text(store.appliedThemeDescription).font(.headline)
            Spacer(minLength: 4)
            if store.livePreviewOverride != nil {
                Button("Stop Preview") { store.endLivePreview() }
                    .keyboardShortcut(.cancelAction).help("Stop Preview (Esc)")
            }
            Picker(
                "Appearance Mode",
                selection: Binding(
                    get: { store.appearance.mode },
                    set: { mode in
                        store.endLivePreview()
                        editingSide = nil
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
    }

    private func themeRowSection(for rowAppearance: ThemeAppearance) -> some View {
        let selectedTheme = store.appearance.resolvedTheme(for: rowAppearance)
        let useExtended = store.appearance.isExtendedPaletteEnabled(for: rowAppearance)
        let isRowPreviewing = store.livePreviewOverride?.theme.appearance == rowAppearance

        let allThemes = ThemeCatalog.themes(for: rowAppearance, customThemes: store.appearance.customThemes)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    store.beginLivePreview(theme: selectedTheme, useExtendedPalette: useExtended)
                } label: {
                    Label(
                        "Preview on Current Document",
                        systemImage: isRowPreviewing ? "eye.slash.fill" : "eye"
                    )
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(isRowPreviewing || store.currentDocumentID == nil)
                Spacer(minLength: 8)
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
                    store.endLivePreview()
                    editorMode = .createNew(from: selectedTheme, useExtendedPalette: useExtended)
                } label: {
                    Label("New", systemImage: "plus")
                }
                .controlSize(.small)
                .help("Create a new custom \(rowAppearance.displayName.lowercased()) theme starting from \(selectedTheme.name)")
            }

            .padding(.horizontal, 20)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 182), spacing: 12)], spacing: 18) {
                    ForEach(allThemes) { theme in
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
                                store.endLivePreview()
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
                }.padding(.horizontal, 16).padding(.vertical, 6)
            }
            .id(rowAppearance)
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
