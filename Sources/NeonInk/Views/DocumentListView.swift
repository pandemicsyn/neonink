import NeonInkCore
import SwiftUI

struct DocumentListView: View {
    @Bindable var store: AppStore
    @State private var keyboardSelectedIndex: Int = 0
    @State private var hasKeyboardSelection: Bool = false

    private var scopeTitle: String {
        switch store.selectedSidebar {
        case .allLibraries:
            return "All Libraries"
        case .library(let id):
            return store.library(for: id)?.displayName ?? "Library"
        case .folder(_, let relativePath):
            return relativePath
        }
    }

    private var scopeSubtitle: String? {
        switch store.selectedSidebar {
        case .folder(let id, _):
            return store.library(for: id)?.displayName
        case .allLibraries, .library:
            return nil
        }
    }

    private var selectedOfflineLibrary: LibraryRecord? {
        guard let libID = store.selectedSidebar.libraryID,
              store.offlineLibraryIDs.contains(libID) else {
            return nil
        }
        return store.library(for: libID)
    }

    var body: some View {
        let colors = store.activeColors
        let documents = store.visibleDocuments
        let duplicates = store.duplicateFileNamesInVisibleList
        let isAllLibraries = (store.selectedSidebar == .allLibraries)

        VStack(spacing: 0) {
            header(count: documents.count, colors: colors)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if store.libraries.isEmpty {
                noLibrariesEmptyState(colors: colors)
            } else if let offlineLib = selectedOfflineLibrary {
                offlineLibraryEmptyState(library: offlineLib, colors: colors)
            } else if documents.isEmpty {
                noDocumentsEmptyState(colors: colors)
            } else {
                let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: documents.count) ?? 0
                let keyboardSelectedID: DocumentID? = (hasKeyboardSelection && documents.indices.contains(safeIndex))
                    ? documents[safeIndex].id
                    : nil

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(documents.enumerated()), id: \.element.id) { index, item in
                                let libraryName = store.library(for: item.libraryID)?.displayName ?? "Library"
                                let isDuplicate = duplicates.contains(item.fileName.lowercased())
                                let isSelected = (store.currentDocumentID == item.id)

                                DocumentRowView(
                                    item: item,
                                    libraryName: libraryName,
                                    isSelected: isSelected,
                                    isKeyboardFocused: keyboardSelectedID == item.id,
                                    emphasizeDisambiguation: isAllLibraries || isDuplicate,
                                    isDuplicateFileName: isDuplicate,
                                    colors: colors
                                ) {
                                    keyboardSelectedIndex = index
                                    hasKeyboardSelection = false
                                    store.openDocument(item.id)
                                }
                                .id(item.id)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: keyboardSelectedIndex) { _, newIndex in
                        if hasKeyboardSelection, documents.indices.contains(newIndex) {
                            proxy.scrollTo(documents[newIndex].id, anchor: .center)
                        }
                    }
                }
            }
        }
        .background(colors.listBackground.swiftUIColor)
        .onAppear {
            syncKeyboardSelection(with: documents)
        }
        .onChange(of: store.currentDocumentID) { _, _ in
            syncKeyboardSelection(with: documents)
        }
        .onChange(of: store.listFilterQuery) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: documents.count) { _, newCount in
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: newCount) ?? 0
        }
        .onKeyPress(.upArrow) {
            guard !documents.isEmpty else { return .ignored }
            let baseIndex = hasKeyboardSelection
                ? keyboardSelectedIndex
                : (documents.firstIndex(where: { $0.id == store.currentDocumentID }) ?? 0)
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: baseIndex,
                delta: -1,
                count: documents.count
            )
            hasKeyboardSelection = true
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !documents.isEmpty else { return .ignored }
            let baseIndex = hasKeyboardSelection
                ? keyboardSelectedIndex
                : (documents.firstIndex(where: { $0.id == store.currentDocumentID }) ?? 0)
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: baseIndex,
                delta: 1,
                count: documents.count
            )
            hasKeyboardSelection = true
            return .handled
        }
        .onKeyPress(.return) {
            guard let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: documents.count) else {
                return .ignored
            }
            hasKeyboardSelection = false
            store.openDocument(documents[idx].id)
            return .handled
        }
        .onKeyPress(.escape) {
            if !store.listFilterQuery.isEmpty {
                store.listFilterQuery = ""
                return .handled
            }
            if hasKeyboardSelection {
                hasKeyboardSelection = false
                return .handled
            }
            return .ignored
        }
    }

    private func syncKeyboardSelection(with documents: [DocumentItem]) {
        if let currentID = store.currentDocumentID,
           let idx = documents.firstIndex(where: { $0.id == currentID }) {
            keyboardSelectedIndex = idx
        } else {
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: documents.count) ?? 0
        }
    }

    // MARK: - Header

    private func header(count: Int, colors: ThemePaletteColors) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    if let scopeSubtitle {
                        Text(scopeSubtitle)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                    }
                    Text(scopeTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                }

                Spacer(minLength: 4)

                Text(count == 1 ? "1 document" : "\(count) documents")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize()
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                TextField("Filter documents…", text: $store.listFilterQuery)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .accessibilityLabel("Filter documents")
                    .accessibilityHint("Type to filter visible documents by name, path, or library")

                if !store.listFilterQuery.isEmpty {
                    Button {
                        store.listFilterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(colors.windowBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Empty States

    private func noLibrariesEmptyState(colors: ThemePaletteColors) -> some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "folder.badge.plus")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text("Add a folder to start reading")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .multilineTextAlignment(.center)

            Text("Point Neon Ink at any folder of Markdown notes or HTML reports. Your files are opened strictly read-only.")
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 220)

            Button {
                store.presentAddLibraryPanel()
            } label: {
                Label("Add Library", systemImage: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.windowBackground.swiftUIColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(colors.accent.swiftUIColor)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add Library")
            .accessibilityHint("Choose a local folder to add as a library")

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func offlineLibraryEmptyState(library: LibraryRecord, colors: ThemePaletteColors) -> some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text("“\(library.displayName)” is offline")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .multilineTextAlignment(.center)

            Text("The folder at \(library.rootPath) could not be reached. Reconnect it if the folder was moved or unmounted.")
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 230)

            Button {
                store.presentReconnectPanel(for: library.id)
            } label: {
                Label("Reconnect Folder…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.orange.opacity(0.14))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reconnect \(library.displayName)")

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func noDocumentsEmptyState(colors: ThemePaletteColors) -> some View {
        let hasFilter = !store.listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 10) {
            Spacer()

            Image(systemName: hasFilter ? "line.3.horizontal.decrease.circle" : "doc.text.magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(hasFilter ? "No matching documents" : "No documents found")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Text(
                hasFilter
                    ? "Try a different filter term or clear the filter."
                    : "This scope does not contain any Markdown or HTML documents."
            )
            .font(.system(size: 12))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 220)

            if hasFilter {
                Button {
                    store.listFilterQuery = ""
                } label: {
                    Text("Clear Filter")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(colors.windowBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

private struct DocumentRowView: View {
    let item: DocumentItem
    let libraryName: String
    let isSelected: Bool
    let isKeyboardFocused: Bool
    let emphasizeDisambiguation: Bool
    let isDuplicateFileName: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered = false

    private var formatIconName: String {
        switch item.format {
        case .markdown: return "doc.text"
        case .html: return "globe"
        }
    }

    private var showDistinctFileName: Bool {
        let baseName = (item.fileName as NSString).deletingPathExtension
        return baseName.caseInsensitiveCompare(item.title) != .orderedSame
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: formatIconName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isSelected
                                ? colors.accent.swiftUIColor
                                : (item.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                        )
                        .frame(width: 15)
                        .accessibilityHidden(true)

                    Text(item.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if item.format == .html {
                        Text("HTML")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(colors.link.swiftUIColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(colors.link.swiftUIColor.opacity(0.14))
                            )
                            .overlay(
                                Capsule()
                                    .stroke(colors.link.swiftUIColor.opacity(0.35), lineWidth: 1)
                            )
                    }
                }

                if showDistinctFileName {
                    Text(item.fileName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 21)
                }

                HStack(alignment: .center, spacing: 6) {
                    Text(libraryName)
                        .font(.system(size: 10, weight: emphasizeDisambiguation ? .semibold : .medium))
                        .foregroundStyle(
                            emphasizeDisambiguation
                                ? colors.accent.swiftUIColor
                                : colors.mutedText.swiftUIColor
                        )
                        .padding(.horizontal, emphasizeDisambiguation ? 6 : 0)
                        .padding(.vertical, emphasizeDisambiguation ? 2 : 0)
                        .background(
                            Capsule()
                                .fill(
                                    emphasizeDisambiguation
                                        ? colors.accent.swiftUIColor.opacity(0.14)
                                        : Color.clear
                                )
                        )
                        .overlay(
                            Capsule()
                                .stroke(
                                    emphasizeDisambiguation
                                        ? colors.accent.swiftUIColor.opacity(0.35)
                                        : Color.clear,
                                    lineWidth: 1
                                )
                        )
                        .lineLimit(1)

                    if !emphasizeDisambiguation {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .accessibilityHidden(true)
                    }

                    Text(item.relativePath)
                        .font(.system(size: 11, weight: isDuplicateFileName ? .medium : .regular))
                        .foregroundStyle(
                            emphasizeDisambiguation
                                ? colors.text.swiftUIColor.opacity(0.82)
                                : colors.mutedText.swiftUIColor
                        )
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .padding(.leading, 21)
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
                        (isSelected || isKeyboardFocused)
                            ? colors.accent.swiftUIColor.opacity(isKeyboardFocused ? 0.75 : 0.45)
                            : colors.border.swiftUIColor.opacity(isHovered ? 0.8 : 0.0),
                        lineWidth: isKeyboardFocused ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(
            "\(item.title), \(item.format == .html ? "HTML report" : "Markdown document"), in \(libraryName), path \(item.relativePath)"
        )
        .accessibilityHint("Open document in the reader")
        .accessibilityAddTraits((isSelected || isKeyboardFocused) ? .isSelected : [])
    }

    private var rowBackground: Color {
        if isSelected || isKeyboardFocused {
            return colors.selection.swiftUIColor
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.45)
        }
        return Color.clear
    }
}
