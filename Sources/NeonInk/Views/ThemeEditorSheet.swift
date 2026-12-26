import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

enum ThemeEditorMode: Identifiable {
    case createNew(from: ThemeDefinition, useExtendedPalette: Bool)
    case edit(theme: ThemeDefinition, useExtendedPalette: Bool)

    var id: String {
        switch self {
        case .createNew(let source, _):
            return "new-\(source.id)"
        case .edit(let theme, _):
            return "edit-\(theme.id)"
        }
    }
}

struct ThemeEditorSheet: View {
    let store: AppearanceStore
    let mode: ThemeEditorMode

    @Environment(\.dismiss) private var dismiss

    private let themeID: String
    private let appearance: ThemeAppearance
    private let basePaletteID: String
    private let headerTitle: String
    private let headerSubtitle: String

    @State private var themeName: String
    @State private var overrides: [ThemeColorRole: HexColor]
    @State private var landscape: LandscapePalette?
    @State private var showsLandscape = false
    @State private var undoStack: [ThemeDefinition] = []
    private enum EditedRole: Equatable {
        case theme(ThemeColorRole)
        case landscape(WritableKeyPath<LandscapePalette, HexColor>)
    }

    @State private var lastEditedRole: EditedRole?
    @State private var lastEditTime: Date = .distantPast
    private enum Field: Hashable {
        case hex(ThemeColorRole), well(ThemeColorRole)
    }

    @FocusState private var focusedField: Field?
    @State private var selectedRole: ThemeColorRole?
    @State private var section: ThemeColorSection = .reader
    @State private var showsExtendedColors = false
    @State private var invalidEntries: [ThemeColorRole: String] = [:]
    @State private var previewInReader: Bool = false
    @State private var previewExtendedPalette: Bool

    init(store: AppearanceStore, mode: ThemeEditorMode) {
        self.store = store
        self.mode = mode

        switch mode {
        case .createNew(let source, let useExtended):
            let existingNames = ThemeCatalog.themes(
                for: source.appearance,
                customThemes: store.appearance.customThemes
            ).map(\.name)
            self.themeID = "custom-\(UUID().uuidString.lowercased())"
            self.appearance = source.appearance
            self.basePaletteID = source.isBuiltIn ? source.id : source.basePaletteID
            self.headerTitle = "New \(source.appearance.displayName) Theme"
            self.headerSubtitle = "Based on \(source.name)"
            _themeName = State(initialValue: ThemeCatalog.uniqueCustomName(basedOn: source.name, existingNames: existingNames))
            _landscape = State(initialValue: source.landscape)
            _overrides = State(initialValue: source.overrides)
            _previewExtendedPalette = State(initialValue: useExtended)

        case .edit(let theme, let useExtended):
            _landscape = State(initialValue: theme.landscape)
            if theme.isBuiltIn {
                let existingNames = ThemeCatalog.themes(
                    for: theme.appearance,
                    customThemes: store.appearance.customThemes
                ).map(\.name)
                self.themeID = "custom-\(UUID().uuidString.lowercased())"
                self.appearance = theme.appearance
                self.basePaletteID = theme.id
                self.headerTitle = "Customize Copy"
                self.headerSubtitle = "Creating a custom copy of \(theme.name)"
                _themeName = State(initialValue: ThemeCatalog.uniqueCustomName(basedOn: theme.name, existingNames: existingNames))
                _overrides = State(initialValue: theme.overrides)
                _previewExtendedPalette = State(initialValue: useExtended)
            } else {
                self.themeID = theme.id
                self.appearance = theme.appearance
                self.basePaletteID = theme.basePaletteID
                self.headerTitle = "Edit Custom Theme"
                let baseName = ThemeCatalog.builtInTheme(id: theme.basePaletteID)?.name ?? theme.basePaletteID
                self.headerSubtitle = "Based on \(baseName)"
                _themeName = State(initialValue: theme.name)
                _overrides = State(initialValue: theme.overrides)
                _previewExtendedPalette = State(initialValue: useExtended)
            }
        }
    }

    private var baseColors: ThemePaletteColors {
        ThemeCatalog.baseColors(for: basePaletteID, fallbackAppearance: appearance)
    }

    private var resolvedColors: ThemePaletteColors {
        baseColors.applying(overrides)
    }

    private var trimmedName: String {
        themeName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && invalidEntries.isEmpty
    }

    private var draftTheme: ThemeDefinition {
        ThemeDefinition(
            id: themeID,
            name: trimmedName.isEmpty ? "Untitled Theme" : trimmedName,
            appearance: appearance,
            group: .custom,
            basePaletteID: basePaletteID,
            overrides: overrides,
            landscape: landscape
        )
    }

    var body: some View {
        let colors = resolvedColors
        let contrastReport = colors.contrastReport()

        VStack(spacing: 0) {
            editorHeader
            Divider()

            HStack(spacing: 0) {
                colorPickerColumn(colors: colors)
                    .frame(width: 340)

                Divider()

                previewColumn(colors: colors, contrastReport: contrastReport)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            editorFooter
        }
        .frame(minWidth: 880, idealWidth: 940, minHeight: 640, idealHeight: 700)
        .onDisappear {
            store.endLivePreview()
        }
        .onChange(of: focusedField) { _, newValue in
            switch newValue {
            case .hex(let role), .well(let role): selectedRole = role
            case nil: break
            }
        }
        .onChange(of: previewInReader) { _, isEnabled in
            if isEnabled {
                store.beginLivePreview(theme: draftTheme, useExtendedPalette: previewExtendedPalette)
            } else {
                store.endLivePreview()
            }
        }
        .onChange(of: previewExtendedPalette) { _, _ in
            syncLivePreviewIfNeeded()
        }
    }

    // MARK: - Header & Footer

    private var editorHeader: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(headerTitle)
                        .font(.title3.weight(.semibold))

                    Label(
                        appearance.displayName,
                        systemImage: appearance == .light ? "sun.max.fill" : "moon.stars.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                }

                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Text("Name")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                TextField("Theme name", text: $themeName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .onChange(of: themeName) { _, _ in
                        syncLivePreviewIfNeeded()
                    }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var editorFooter: some View {
        HStack(spacing: 12) {
            Button {
                undoLastChange()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(undoStack.isEmpty)
            .help("Undo the last color change")

            Button {
                resetAllOverrides()
            } label: {
                Label("Reset All", systemImage: "arrow.counterclockwise")
            }
            .disabled(overrides.isEmpty && invalidEntries.isEmpty && landscape == nil)
            .help("Reset all color overrides back to the base palette")

            if draftTheme.customColorCount > 0 {
                Text("\(draftTheme.customColorCount) customized")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle("Preview in Reader", isOn: $previewInReader)
                .toggleStyle(.checkbox)

            Divider()
                .frame(height: 18)

            Button("Cancel") {
                cancelAndClose()
            }
            .keyboardShortcut(.cancelAction)

            Button("Save") {
                saveAndClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Color Picker Column

    private func colorPickerColumn(colors: ThemePaletteColors) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Colors", selection: $section) {
                ForEach(ThemeColorSection.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }.pickerStyle(.segmented).labelsHidden()
                .onChange(of: section) { _, newValue in
                    selectedRole = newValue.roles.first
                }

            if trimmedName.isEmpty {
                Text("Enter a theme name before saving.").foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                if let invalid = ThemeColorRole.allCases.first(where: { invalidEntries[$0] != nil }) {
                    Button("Fix \(invalid.displayName) before saving") {
                        if let group = ThemeColorSection.allCases.first(where: { $0.roles.contains(invalid) }) {
                            section = group
                        } else {
                            showsExtendedColors = true
                        }
                        Task { @MainActor in
                            await Task.yield()
                            proxy.scrollTo(invalid, anchor: .center)
                            focusedField = .hex(invalid)
                        }
                    }.buttonStyle(.link)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        DisclosureGroup("Landscape", isExpanded: $showsLandscape) {
                            landscapeControls
                        }
                        .onChange(of: showsLandscape) { _, expanded in
                            if expanded { selectedRole = nil }
                        }
                        .padding(.vertical, 6)
                        Divider()
                        ForEach(section.roles) { role in
                            colorPickerRow(role: role, currentHex: colors[role])
                        }
                        Divider()
                        DisclosureGroup("Extended colors", isExpanded: $showsExtendedColors) {
                            ForEach(ThemeColorRole.extendedRoles) { role in
                                colorPickerRow(role: role, currentHex: colors[role])
                            }
                        }.padding(.vertical, 6)
                    }
                }.id(section)
            }
        }
        .padding(14)
    }

    private var landscapeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Landscape colors", selection: Binding(
                get: { landscape != nil },
                set: { setLandscape($0 ? .automatic(for: resolvedColors) : nil) }
            )) {
                Text("Automatic").tag(false)
                Text("Handpicked").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if landscape != nil {
                landscapeWell("Primary aurora", \.primary)
                landscapeWell("Secondary aurora", \.secondary)
                landscapeWell("Distant peaks", \.peak)
                landscapeWell("Forest", \.forest)
            } else {
                Text("The landscape follows your reading background and accent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }

    private func landscapeWell(_ label: String, _ path: WritableKeyPath<LandscapePalette, HexColor>) -> some View {
        ColorPicker(label, selection: Binding(
            get: { (landscape ?? .automatic(for: resolvedColors))[keyPath: path].swiftUIColor },
            set: { color in
                guard var palette = landscape else { return }
                let picked = HexColor(nsColor: NSColor(color))
                palette[keyPath: path] = HexColor(red: picked.red, green: picked.green, blue: picked.blue)
                setLandscape(palette, role: .landscape(path))
            }
        ), supportsOpacity: false)
    }

    private func setLandscape(_ palette: LandscapePalette?, role: EditedRole? = nil) {
        selectedRole = nil
        guard landscape != palette else { return }
        recordEdit(role)
        landscape = palette
        syncLivePreviewIfNeeded()
    }

    private func colorPickerRow(role: ThemeColorRole, currentHex: HexColor) -> some View {
        let isOverridden = overrides[role] != nil
        let isInvalid = invalidEntries[role] != nil

        return VStack(alignment: .leading, spacing: 5) {
            Text(role.displayName)
                .fontWeight(isOverridden ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .onTapGesture { focusedField = .hex(role) }

            HStack(spacing: 8) {
                TextField("\(role.displayName) hex value", text: Binding(
                    get: { invalidEntries[role] ?? currentHex.hex },
                    set: { raw in
                        if let hex = ThemeColorSection.parseValue(raw) {
                            invalidEntries[role] = nil
                            setColor(hex, for: role)
                        } else {
                            invalidEntries[role] = raw
                        }
                    }
                ))
                .font(.system(.body, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: 108)
                .focused($focusedField, equals: .hex(role))
                .accessibilityLabel("\(role.displayName) hex value")
                .accessibilityHint("Enter six or eight hexadecimal digits.")
                ColorPicker(role.displayName, selection: colorBinding(for: role), supportsOpacity: false)
                    .labelsHidden()
                    .focused($focusedField, equals: .well(role))
                    .accessibilityLabel("\(role.displayName) color, \(currentHex.hex)")
                Spacer(minLength: 4)
                if isInvalid || isOverridden {
                    Button(isInvalid ? "Revert" : "Reset") {
                        selectedRole = role
                        if isInvalid { invalidEntries[role] = nil }
                        else { resetColor(for: role) }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(isInvalid ? "Revert" : "Reset") \(role.displayName)")
                    .help(isInvalid ? "Restore \(currentHex.hex)" : "Restore \(baseColors[role].hex)")
                }
            }
            if isInvalid {
                Text("Use six or eight hex digits, like #0058CC.").font(.caption).foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(selectedRole == role ? Color.accentColor.opacity(0.12) : .clear, in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { selectedRole = role })
        .id(role)
    }

    // MARK: - Live Sample Preview Column

    private func previewColumn(colors: ThemePaletteColors, contrastReport: ThemeContrastReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Live Preview")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Toggle("Extended palette", isOn: $previewExtendedPalette)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if showsLandscape, selectedRole == nil {
                ReaderLandscapePreview(theme: draftTheme)
                    .frame(height: 180)
                    .background(colors.readerBackground.swiftUIColor)
                    .clipShape(.rect(cornerRadius: 10))
            } else {
                ThemeWorkspacePreview(colors: colors, extended: previewExtendedPalette, role: selectedRole)
            }
            ScrollView {
                contrastBanner(report: contrastReport)
                liveSampleDocument(colors: colors)
                    .background(colors.windowBackground.swiftUIColor)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func contrastBanner(report: ThemeContrastReport) -> some View {
        if report.hasWarnings {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Low Contrast Warning")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(report.issues.count) \(report.issues.count == 1 ? "issue" : "issues")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(report.issues) { issue in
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
                        .foregroundStyle(.primary)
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
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label("Contrast checks passed", systemImage: "checkmark.shield.fill")
                    .font(.caption.weight(.medium))
                Text(String(format: "Text %.1f:1 · Link %.1f:1 · Code %.1f:1",
                            report.textContrast, report.linkContrast, report.codeContrast))
                Text(String(format: "List %.1f:1 · Hover %.1f:1 · Selected %.1f:1",
                            report.listContrast, report.hoverContrast, report.selectionContrast))
            }
            .font(.system(size: 11, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.green.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.green.opacity(0.3), lineWidth: 1)
            )
        }
    }

    private func liveSampleDocument(colors: ThemePaletteColors) -> some View {
        let h1Color = (previewExtendedPalette ? colors.heading1 : colors.text).swiftUIColor
        let h2Color = (previewExtendedPalette ? colors.heading2 : colors.text).swiftUIColor
        let markerColor = (previewExtendedPalette ? colors.listMarker : colors.accent).swiftUIColor
        let quoteBarColor = (previewExtendedPalette ? colors.blockquoteBar : colors.accent).swiftUIColor
        let quoteTextColor = (previewExtendedPalette ? colors.blockquoteText : colors.mutedText).swiftUIColor

        return VStack(alignment: .leading, spacing: 14) {
            // H1
            Text("Neon Ink Reader Spec")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(h1Color)

            // Prose paragraph with bold, underlined link, and inline code
            VStack(alignment: .leading, spacing: 8) {
                sampleProseText(colors: colors)
                    .font(.system(size: 13.5))
                    .lineSpacing(4)

                HStack(spacing: 6) {
                    Text("Inline code:")
                        .font(.system(size: 12.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)

                    Text("ThemeCatalog.resolveColors(for:)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(colors.inlineCodeText.swiftUIColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(colors.inlineCodeBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(colors.border.swiftUIColor.opacity(0.6), lineWidth: 0.5)
                        )
                }
            }

            // H2 + list item
            VStack(alignment: .leading, spacing: 6) {
                Text("Syntax & Structured Content")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(h2Color)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(markerColor)
                    Text("This is how selected text looks.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(colors.selection.swiftUIColor)
                        )
                }
            }

            // Fenced Code Block
            sampleCodeBlock(colors: colors)

            // Compact 2-column Markdown Table
            sampleTable(colors: colors)

            // Blockquote
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(quoteBarColor)
                    .frame(width: 3)
                Text("“Change themes and keep your place on the page.”")
                    .font(.system(size: 12.5).italic())
                    .foregroundStyle(quoteTextColor)
            }
            .fixedSize(horizontal: false, vertical: true)

            // Review Comment Callout Box
            reviewCommentCallout(colors: colors, barColor: quoteBarColor)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.readerBackground.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(colors.border.swiftUIColor, lineWidth: 0.75)
        )
        .padding(12)
    }

    private func sampleProseText(colors: ThemePaletteColors) -> Text {
        let lead = Text("A calm, fast Markdown workspace with ")
            .foregroundStyle(colors.text.swiftUIColor)
        let bold = Text("high-contrast typography")
            .fontWeight(.semibold)
            .foregroundStyle(colors.text.swiftUIColor)
        let mid = Text(", predictable ")
            .foregroundStyle(colors.text.swiftUIColor)
        let link = Text("underlined links")
            .foregroundStyle(colors.link.swiftUIColor)
            .underline(true, color: colors.link.swiftUIColor)
        let tail = Text(" and native selection.")
            .foregroundStyle(colors.text.swiftUIColor)
        return Text("\(lead)\(bold)\(mid)\(link)\(tail)")
    }

    private func sampleCodeBlock(colors: ThemePaletteColors) -> some View {
        let keyword = (previewExtendedPalette ? colors.syntaxKeyword : colors.codeText).swiftUIColor
        let typeColor = (previewExtendedPalette ? colors.syntaxType : colors.codeText).swiftUIColor
        let callColor = (previewExtendedPalette ? colors.syntaxCall : colors.codeText).swiftUIColor
        let stringColor = (previewExtendedPalette ? colors.syntaxString : colors.codeText).swiftUIColor
        let numberColor = (previewExtendedPalette ? colors.syntaxNumber : colors.codeText).swiftUIColor
        let commentColor = (previewExtendedPalette ? colors.syntaxComment : colors.mutedText).swiftUIColor
        let propertyColor = (previewExtendedPalette ? colors.syntaxProperty : colors.codeText).swiftUIColor
        let prepColor = (previewExtendedPalette ? colors.syntaxPreprocessing : colors.codeText).swiftUIColor
        let plain = colors.codeText.swiftUIColor

        let line1 = Text("\(Text("#if ").foregroundStyle(prepColor))\(Text("os(macOS)").foregroundStyle(plain))")
        let line2 = Text("// Resolve contrast before applying").foregroundStyle(commentColor)
        let line3 = Text(
            "\(Text("func ").foregroundStyle(keyword))\(Text("checkContrast").foregroundStyle(callColor))\(Text("(palette: ").foregroundStyle(plain))\(Text("ThemePaletteColors").foregroundStyle(typeColor))\(Text(") -> ").foregroundStyle(plain))\(Text("Bool").foregroundStyle(typeColor))\(Text(" {").foregroundStyle(plain))"
        )
        let line4 = Text(
            "\(Text("    let ").foregroundStyle(keyword))\(Text("report = palette.").foregroundStyle(plain))\(Text("contrastReport").foregroundStyle(callColor))\(Text("()").foregroundStyle(plain))"
        )
        let line5 = Text(
            "\(Text("    let ").foregroundStyle(keyword))\(Text("grade = ").foregroundStyle(plain))\(Text("\"WCAG AA\"").foregroundStyle(stringColor))"
        )
        let line6 = Text(
            "\(Text("    return ").foregroundStyle(keyword))\(Text("report.").foregroundStyle(plain))\(Text("textContrast").foregroundStyle(propertyColor))\(Text(" >= ").foregroundStyle(plain))\(Text("4.5").foregroundStyle(numberColor))\(Text(" && !grade.isEmpty").foregroundStyle(plain))"
        )
        let line7 = Text("}").foregroundStyle(plain)

        return VStack(alignment: .leading, spacing: 3) {
            line1
            line2
            line3
            line4
            line5
            line6
            line7
        }
        .font(.system(size: 11.5, design: .monospaced))
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.codeBackground.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(colors.border.swiftUIColor, lineWidth: 0.75)
        )
    }

    private func sampleTable(colors: ThemePaletteColors) -> some View {
        VStack(spacing: 0) {
            // Header row
            HStack(spacing: 0) {
                Text("Surface")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle()
                    .fill(colors.tableBorder.swiftUIColor)
                    .frame(width: 1)

                Text("Color setting")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(colors.tableHeaderBackground.swiftUIColor)

            Rectangle()
                .fill(colors.tableBorder.swiftUIColor)
                .frame(height: 1)

            tableRow(surface: "Reader background", token: "readerBackground", colors: colors)

            Rectangle()
                .fill(colors.tableBorder.swiftUIColor)
                .frame(height: 1)

            tableRow(surface: "Code block", token: "codeBackground", colors: colors)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(colors.tableBorder.swiftUIColor, lineWidth: 1)
        )
    }

    private func tableRow(surface: String, token: String, colors: ThemePaletteColors) -> some View {
        HStack(spacing: 0) {
            Text(surface)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(colors.tableBorder.swiftUIColor)
                .frame(width: 1)

            Text(token)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(colors.readerBackground.swiftUIColor)
    }

    private func reviewCommentCallout(colors: ThemePaletteColors, barColor: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(barColor)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.accent.swiftUIColor)
                    Text("Review Comment")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)

                    Spacer()

                    Label("Resolved", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(colors.selection.swiftUIColor)
                        )
                }

                Text("Keep the links underlined in both modes.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)

                Text("@alex · line 42 · just now")
                    .font(.system(size: 10.5))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.sidebarBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    // MARK: - Editing, Undo & Actions

    private func colorBinding(for role: ThemeColorRole) -> Binding<Color> {
        Binding<Color>(
            get: { resolvedColors[role].swiftUIColor },
            set: { newColor in
                invalidEntries[role] = nil
                selectedRole = role
                let hex = HexColor(nsColor: NSColor(newColor))
                setColor(hex, for: role)
            }
        )
    }

    private func recordEdit(_ role: EditedRole?) {
        let now = Date()
        let shouldCoalesce = role != nil && lastEditedRole == role && now.timeIntervalSince(lastEditTime) < 0.6
        if !shouldCoalesce {
            pushUndoSnapshot()
        }
        lastEditedRole = role
        lastEditTime = now
    }

    private func setColor(_ hex: HexColor, for role: ThemeColorRole) {
        selectedRole = role
        guard resolvedColors[role] != hex else { return }
        recordEdit(.theme(role))

        if hex == baseColors[role] {
            overrides.removeValue(forKey: role)
        } else {
            overrides[role] = hex
        }

        syncLivePreviewIfNeeded()
    }

    private func resetColor(for role: ThemeColorRole) {
        guard overrides[role] != nil else { return }
        pushUndoSnapshot()
        lastEditedRole = nil
        overrides.removeValue(forKey: role)
        syncLivePreviewIfNeeded()
    }

    private func resetAllOverrides() {
        invalidEntries.removeAll()
        guard !overrides.isEmpty || landscape != nil else { return }
        pushUndoSnapshot()
        lastEditedRole = nil
        landscape = nil
        overrides.removeAll()
        syncLivePreviewIfNeeded()
    }

    static func undo(_ stack: inout [ThemeDefinition], invalidEntries: inout [ThemeColorRole: String]) -> ThemeDefinition? {
        guard let previous = stack.popLast() else { return nil }
        invalidEntries.removeAll()
        return previous
    }

    private func undoLastChange() {
        guard let previous = Self.undo(&undoStack, invalidEntries: &invalidEntries) else { return }
        lastEditedRole = nil
        overrides = previous.overrides
        landscape = previous.landscape
        syncLivePreviewIfNeeded()
    }

    private func pushUndoSnapshot() {
        undoStack.append(draftTheme)
        if undoStack.count > 100 {
            undoStack.removeFirst(undoStack.count - 100)
        }
    }

    private func syncLivePreviewIfNeeded() {
        guard previewInReader else { return }
        store.beginLivePreview(theme: draftTheme, useExtendedPalette: previewExtendedPalette)
    }

    private func saveAndClose() {
        guard canSave else { return }
        let finalTheme = draftTheme
        previewInReader = false
        store.saveCustomTheme(finalTheme, selectImmediately: true)
        dismiss()
    }

    private func cancelAndClose() {
        previewInReader = false
        store.endLivePreview()
        dismiss()
    }
}
