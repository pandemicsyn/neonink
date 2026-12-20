import NeonInkCore
import SwiftUI

struct QuickOpenSheet: View {
    @Bindable var store: AppStore

    @State private var query: String = ""
    @State private var scopeToCurrentLibrary: Bool = false
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var currentLibrary: LibraryRecord? {
        guard let libID = store.selectedSidebar.libraryID else { return nil }
        return store.library(for: libID)
    }

    private var effectiveScopeLibraryID: UUID? {
        guard scopeToCurrentLibrary, let currentLibrary else { return nil }
        return currentLibrary.id
    }

    private var results: [QuickOpenResult] {
        QuickOpenEngine.search(
            query: query,
            libraries: store.libraries,
            documentsByLibrary: store.documentsByLibrary,
            scopeLibraryID: effectiveScopeLibraryID
        )
    }

    var body: some View {
        let colors = store.activeColors
        let currentResults = results

        VStack(spacing: 0) {
            searchHeader(colors: colors)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            scopeBar(colors: colors, resultCount: currentResults.count)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            resultsList(results: currentResults, colors: colors)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer(colors: colors)
        }
        .frame(width: 640, height: 470)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear {
            scopeToCurrentLibrary = (currentLibrary != nil)
            selectedIndex = 0
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onChange(of: scopeToCurrentLibrary) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            moveSelection(delta: -1, count: currentResults.count)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(delta: 1, count: currentResults.count)
            return .handled
        }
        .onKeyPress(.return) {
            openSelectedResult(from: currentResults)
            return .handled
        }
        .onKeyPress(.escape) {
            store.isQuickOpenPresented = false
            return .handled
        }
    }

    // MARK: - Search Header

    private func searchHeader(colors: ThemePaletteColors) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            TextField("Quick Open by filename, path, or library…", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                .font(.system(size: 15))
                .foregroundStyle(colors.text.swiftUIColor)
                .focused($isSearchFocused)
                .onSubmit {
                    openSelectedResult(from: results)
                }
                .accessibilityLabel("Quick Open search")
                .accessibilityHint("Type to filter documents, then press Return to open")

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }

            Button {
                store.isQuickOpenPresented = false
            } label: {
                Text("Esc")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(colors.listBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Quick Open")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Scope Bar

    private func scopeBar(colors: ThemePaletteColors, resultCount: Int) -> some View {
        HStack(spacing: 8) {
            if let currentLibrary {
                scopePill(
                    title: "Current Library (\(currentLibrary.displayName))",
                    isSelected: scopeToCurrentLibrary,
                    colors: colors
                ) {
                    scopeToCurrentLibrary = true
                }
            }

            scopePill(
                title: "All Libraries",
                isSelected: !scopeToCurrentLibrary || currentLibrary == nil,
                colors: colors
            ) {
                scopeToCurrentLibrary = false
            }

            Spacer(minLength: 8)

            Text(resultCount == 1 ? "1 match" : "\(resultCount) matches")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private func scopePill(
        title: String,
        isSelected: Bool,
        colors: ThemePaletteColors,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(
                            isSelected ? colors.accent.swiftUIColor.opacity(0.45) : colors.border.swiftUIColor,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scope: \(title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Results List

    @ViewBuilder
    private func resultsList(results: [QuickOpenResult], colors: ThemePaletteColors) -> some View {
        if results.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: store.libraries.isEmpty ? "folder.badge.plus" : "doc.text.magnifyingglass")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                Text(store.libraries.isEmpty ? "No libraries added yet" : "No matching documents")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text(
                    store.libraries.isEmpty
                        ? "Add a local folder first to search and open documents."
                        : "Try a different filename, folder name, or switch scope to All Libraries."
                )
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(colors.listBackground.swiftUIColor)
        } else {
            let safeSelectedIndex = min(max(0, selectedIndex), results.count - 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                            QuickOpenRowView(
                                result: result,
                                isSelected: index == safeSelectedIndex,
                                colors: colors
                            ) {
                                open(result)
                            }
                            .id(result.id)
                        }
                    }
                    .padding(10)
                }
                .background(colors.listBackground.swiftUIColor)
                .onChange(of: selectedIndex) { _, newIndex in
                    if results.indices.contains(newIndex) {
                        proxy.scrollTo(results[newIndex].id, anchor: .center)
                    }
                }
            }
        }
    }

    // MARK: - Footer

    private func footer(colors: ThemePaletteColors) -> some View {
        HStack(spacing: 14) {
            keyHint("↑↓", label: "Navigate", colors: colors)
            keyHint("⏎", label: "Open", colors: colors)
            keyHint("Esc", label: "Close", colors: colors)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private func keyHint(_ key: String, label: String, colors: ThemePaletteColors) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
    }

    // MARK: - Actions

    private func moveSelection(delta: Int, count: Int) {
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    private func openSelectedResult(from currentResults: [QuickOpenResult]) {
        guard store.isQuickOpenPresented, !currentResults.isEmpty else { return }
        let idx = min(max(0, selectedIndex), currentResults.count - 1)
        open(currentResults[idx])
    }

    private func open(_ result: QuickOpenResult) {
        guard store.isQuickOpenPresented else { return }
        store.isQuickOpenPresented = false
        store.openDocument(result.item.id)
    }
}

private struct QuickOpenRowView: View {
    let result: QuickOpenResult
    let isSelected: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered = false

    private var formatIconName: String {
        switch result.item.format {
        case .markdown: return "doc.text"
        case .html: return "globe"
        }
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: formatIconName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isSelected
                                ? colors.accent.swiftUIColor
                                : (result.item.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                        )
                        .frame(width: 15)
                        .accessibilityHidden(true)

                    Text(result.item.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if result.item.fileName.caseInsensitiveCompare(result.item.title) != .orderedSame {
                        Text(result.item.fileName)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 6)

                    Text(result.item.format.badgeLabel)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(
                            result.item.format == .html
                                ? colors.link.swiftUIColor
                                : colors.mutedText.swiftUIColor
                        )
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(
                                    result.item.format == .html
                                        ? colors.link.swiftUIColor.opacity(0.14)
                                        : colors.windowBackground.swiftUIColor
                                )
                        )
                        .overlay(
                            Capsule()
                                .stroke(
                                    result.item.format == .html
                                        ? colors.link.swiftUIColor.opacity(0.35)
                                        : colors.border.swiftUIColor,
                                    lineWidth: 1
                                )
                        )
                }

                HStack(alignment: .center, spacing: 7) {
                    Text(result.libraryName)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(colors.accent.swiftUIColor.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .stroke(colors.accent.swiftUIColor.opacity(0.35), lineWidth: 1)
                        )
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        if result.isDuplicateFileName {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(colors.accent.swiftUIColor)
                                .accessibilityHidden(true)
                        }

                        Text(result.item.relativePath)
                            .font(.system(size: 11, weight: result.isDuplicateFileName ? .semibold : .regular))
                            .foregroundStyle(
                                result.isDuplicateFileName
                                    ? colors.text.swiftUIColor
                                    : colors.mutedText.swiftUIColor
                            )
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .padding(.horizontal, result.isDuplicateFileName ? 6 : 0)
                    .padding(.vertical, result.isDuplicateFileName ? 2 : 0)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(
                                result.isDuplicateFileName
                                    ? colors.codeBackground.swiftUIColor
                                    : Color.clear
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(
                                result.isDuplicateFileName
                                    ? colors.accent.swiftUIColor.opacity(0.4)
                                    : Color.clear,
                                lineWidth: 1
                            )
                    )
                }
                .padding(.leading, 23)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(rowBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSelected ? colors.accent.swiftUIColor.opacity(0.5) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(
            "\(result.item.title), \(result.item.format.badgeLabel), library \(result.libraryName), path \(result.item.relativePath)"
        )
        .accessibilityHint("Press Return or click to open document")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var rowBackground: Color {
        if isSelected {
            return colors.selection.swiftUIColor
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.4)
        }
        return Color.clear
    }
}
