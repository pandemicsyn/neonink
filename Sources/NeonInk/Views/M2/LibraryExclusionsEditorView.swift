import NeonInkCore
import SwiftUI

/// Themed per-library exclusions editor sheet/panel.
///
/// Edits a library's scan/index exclusion rules without modifying any files on disk.
public struct LibraryExclusionsEditorView: View {
    private let libraryID: UUID
    private let libraryName: String
    private let libraryRootPath: String
    private let initialExclusions: [String]
    private let suggestedFolderPaths: [String]
    private let colors: ThemePaletteColors
    private let onSave: (UUID, [String]) -> Void
    private let onCancel: () -> Void

    @State private var draft: LibraryExclusionsDraft
    @State private var newPatternInput: String = ""
    @State private var validationMessage: String?
    @FocusState private var isInputFocused: Bool

    public init(
        libraryID: UUID,
        libraryName: String,
        libraryRootPath: String,
        initialExclusions: [String],
        defaultExclusions: [String] = LibraryRecord.defaultExclusions,
        suggestedFolderPaths: [String] = [],
        colors: ThemePaletteColors,
        onSave: @escaping (UUID, [String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.libraryRootPath = libraryRootPath
        self.initialExclusions = initialExclusions
        self.suggestedFolderPaths = suggestedFolderPaths
        self.colors = colors
        self.onSave = onSave
        self.onCancel = onCancel
        _draft = State(
            initialValue: LibraryExclusionsDraft(
                patterns: initialExclusions,
                defaultPatterns: defaultExclusions
            )
        )
    }

    private var hasUnsavedChanges: Bool {
        draft.hasChanges(comparedTo: initialExclusions)
    }

    private var availableSuggestions: [String] {
        draft.availableSuggestions(from: suggestedFolderPaths)
    }

    public var body: some View {
        VStack(spacing: 0) {
            header

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            inputSection

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if !draft.missingDefaultPatterns.isEmpty {
                missingDefaultsBanner

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            patternsList

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .frame(minWidth: 520, idealWidth: 580, minHeight: 460, idealHeight: 540)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear {
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: newPatternInput) { _, _ in
            if validationMessage != nil {
                validationMessage = nil
            }
        }
        .onKeyPress(.escape) {
            onCancel()
            return .handled
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "folder.badge.minus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Exclusions for “\(libraryName)”")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 8)

                Text(draft.patterns.count == 1 ? "1 rule" : "\(draft.patterns.count) rules")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(colors.sidebarBackground.swiftUIColor)
                    )
                    .overlay(
                        Capsule()
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }

            Text(libraryRootPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.head)

            Text("Excluded folders and patterns are skipped during scanning, search indexing, and inbox checks. Files on disk are never modified.")
                .font(.system(size: 11.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(colors.windowBackground.swiftUIColor)
    }

    // MARK: - Add Pattern Section

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)

                    TextField("Folder name or relative pattern (e.g. drafts, archive, *.generated.html)", text: $newPatternInput)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .focused($isInputFocused)
                        .onSubmit {
                            submitNewPattern()
                        }
                        .accessibilityLabel("New exclusion pattern")
                        .accessibilityHint("Enter a folder name or relative path to exclude, or separate multiple values with commas")

                    if !newPatternInput.isEmpty {
                        Button {
                            newPatternInput = ""
                            validationMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear pattern input")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            validationMessage != nil
                                ? Color.orange.opacity(0.8)
                                : (isInputFocused ? colors.accent.swiftUIColor.opacity(0.6) : colors.border.swiftUIColor),
                            lineWidth: 1
                        )
                )

                Button {
                    submitNewPattern()
                } label: {
                    M2PrimaryButtonLabel("Add", systemImage: "plus", colors: colors)
                }
                .buttonStyle(.plain)
                .disabled(newPatternInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(newPatternInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1.0)
                .accessibilityLabel("Add exclusion pattern")
            }

            if let validationMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(validationMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Validation error: \(validationMessage)")
            }

            if !availableSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("FOLDERS IN THIS LIBRARY")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityAddTraits(.isHeader)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(availableSuggestions, id: \.self) { folderPath in
                                Button {
                                    _ = draft.addPattern(folderPath)
                                    validationMessage = nil
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 9, weight: .bold))
                                        Text(folderPath)
                                            .font(.system(size: 11, design: .monospaced))
                                    }
                                    .foregroundStyle(colors.text.swiftUIColor)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule()
                                            .fill(colors.windowBackground.swiftUIColor)
                                    )
                                    .overlay(
                                        Capsule()
                                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Exclude folder \(folderPath)")
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private var missingDefaultsBanner: some View {
        let missingCount = draft.missingDefaultPatterns.count
        return HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text(
                missingCount == 1
                    ? "1 standard exclusion is currently disabled."
                    : "\(missingCount) standard exclusions are currently disabled."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(colors.text.swiftUIColor)

            Spacer(minLength: 8)

            Button {
                draft.restoreMissingDefaults()
                validationMessage = nil
            } label: {
                M2SecondaryButtonLabel("Restore Defaults", systemImage: "arrow.counterclockwise", colors: colors)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Restore \(missingCount) standard exclusions")
            .accessibilityHint("Re-adds standard build and VCS exclusions while keeping your custom rules")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(colors.accent.swiftUIColor.opacity(0.08))
    }

    // MARK: - Active Patterns List

    @ViewBuilder
    private var patternsList: some View {
        if draft.patterns.isEmpty {
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                tint: colors.accent.swiftUIColor,
                title: "No exclusions configured",
                message: "Every readable Markdown and HTML document in “\(libraryName)” will be scanned and indexed.",
                colors: colors,
                maxMessageWidth: 320
            ) {
                Button {
                    draft.resetToDefaults()
                } label: {
                    M2SecondaryButtonLabel("Restore Standard Defaults", systemImage: "arrow.counterclockwise", colors: colors)
                }
                .buttonStyle(.plain)
            }
            .background(colors.listBackground.swiftUIColor)
        } else {
            let defaults = draft.defaultPatternSet
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(draft.patterns, id: \.self) { pattern in
                        ExclusionPatternRow(
                            pattern: pattern,
                            isDefault: defaults.contains(pattern),
                            colors: colors
                        ) {
                            draft.removePattern(pattern)
                        }
                    }
                }
                .padding(12)
            }
            .background(colors.listBackground.swiftUIColor)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        let customCount = draft.customPatterns.count

        return HStack(spacing: 10) {
            Button {
                draft.resetToDefaults()
                validationMessage = nil
            } label: {
                M2SecondaryButtonLabel("Reset to Defaults", systemImage: "arrow.counterclockwise", colors: colors)
            }
            .buttonStyle(.plain)
            .disabled(draft.matchesDefaults)
            .opacity(draft.matchesDefaults ? 0.45 : 1.0)
            .help("Replace all exclusions with Neon Ink's standard defaults")
            .accessibilityLabel("Reset exclusions to defaults")

            Text(customCount == 0 ? "Standard defaults" : "\(customCount) custom")
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)

            Spacer(minLength: 8)

            Button {
                onCancel()
            } label: {
                M2SecondaryButtonLabel("Cancel", colors: colors)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            Button {
                onSave(libraryID, draft.patterns)
            } label: {
                M2PrimaryButtonLabel("Save Exclusions", systemImage: "checkmark", colors: colors)
            }
            .buttonStyle(.plain)
            .disabled(!hasUnsavedChanges)
            .opacity(hasUnsavedChanges ? 1.0 : 0.5)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Save Exclusions")
            .accessibilityHint("Save exclusion changes and rescan \(libraryName)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    // MARK: - Actions

    private func submitNewPattern() {
        let outcome = draft.addPatterns(fromBatchInput: newPatternInput)
        if let firstError = outcome.errors.first {
            validationMessage = firstError.errorDescription
            if !outcome.added.isEmpty {
                newPatternInput = ""
            }
        } else {
            validationMessage = nil
            newPatternInput = ""
        }
    }
}

private struct ExclusionPatternRow: View {
    let pattern: String
    let isDefault: Bool
    let colors: ThemePaletteColors
    let onRemove: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isDefault ? "folder.badge.minus" : "slider.horizontal.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isDefault ? colors.mutedText.swiftUIColor : colors.accent.swiftUIColor)
                .frame(width: 16)
                .accessibilityHidden(true)

            Text(pattern)
                .font(.system(size: 12.5, weight: isDefault ? .regular : .medium, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            Text(isDefault ? "Default" : "Custom")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isDefault ? colors.mutedText.swiftUIColor : colors.accent.swiftUIColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(
                            isDefault
                                ? colors.windowBackground.swiftUIColor
                                : colors.accent.swiftUIColor.opacity(0.14)
                        )
                )
                .overlay(
                    Capsule()
                        .stroke(
                            isDefault
                                ? colors.border.swiftUIColor
                                : colors.accent.swiftUIColor.opacity(0.35),
                            lineWidth: 1
                        )
                )

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isHovered ? colors.windowBackground.swiftUIColor : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove exclusion “\(pattern)”")
            .accessibilityLabel("Remove exclusion \(pattern)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovered ? colors.selection.swiftUIColor.opacity(0.45) : colors.windowBackground.swiftUIColor.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor.opacity(0.75), lineWidth: 1)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(pattern), \(isDefault ? "default exclusion" : "custom exclusion")")
        .accessibilityAction(named: "Remove") {
            onRemove()
        }
    }
}
