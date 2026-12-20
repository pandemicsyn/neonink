import Accessibility
import NeonInkCore
import SwiftUI

struct DocumentListView: View {
    @Bindable var store: AppStore
    @FocusState private var isFilterFocused: Bool
    @State private var keyboardSelection: DocumentID?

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
        let selectedIndex = isFilterFocused ? Self.selectionIndex(in: documents, preferred: keyboardSelection) : nil
        let selectedID = selectedIndex.map { documents[$0].id }
        let accessibilityID = Self.accessibilitySelection(highlighted: selectedID, open: store.currentDocumentID)
        let duplicates = store.duplicateFileNamesInVisibleList
        let isAllLibraries = (store.selectedSidebar == .allLibraries)

        VStack(spacing: 0) {
            header(documents: documents, selectedIndex: selectedIndex, duplicates: duplicates, colors: colors)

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
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(documents) { item in
                                let libraryName = store.library(for: item.libraryID)?.displayName ?? "Library"
                                let isDuplicate = duplicates.contains(item.fileName.lowercased())

                                DocumentRowView(
                                    item: item,
                                    libraryName: libraryName,
                                    isOpen: store.currentDocumentID == item.id,
                                    isKeyboardFocused: selectedID == item.id,
                                    isAccessibilitySelected: accessibilityID == item.id,
                                    emphasizeDisambiguation: isAllLibraries || isDuplicate,
                                    isDuplicateFileName: isDuplicate,
                                    colors: colors
                                ) {
                                    isFilterFocused = false
                                    store.openDocument(item.id)
                                }
                                .id(item.id)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: selectedID, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .background(colors.listBackground.swiftUIColor)
        .onChange(of: isFilterFocused) { _, focused in
            if focused {
                keyboardSelection = store.listFilterQuery.isEmpty ? store.currentDocumentID : nil
            }
        }
        .onChange(of: store.listFilterQuery) { _, _ in
            keyboardSelection = nil
        }
    }

    /// A filter starts at the first match. A watcher refresh keeps the highlighted
    /// document selected by identity even if its position changes.
    static func selection(in documents: [DocumentItem], preferred: DocumentID?, movingBy delta: Int = 0) -> DocumentID? {
        selectionIndex(in: documents, preferred: preferred, movingBy: delta).map { documents[$0].id }
    }

    private static func selectionIndex(in documents: [DocumentItem], preferred: DocumentID?, movingBy delta: Int = 0) -> Int? {
        guard !documents.isEmpty else { return nil }
        let current = preferred.flatMap { id in documents.firstIndex { $0.id == id } } ?? 0
        return M2KeyboardNavigation.movedIndex(current: current, delta: delta, count: documents.count)
    }

    static func selectionAnnouncement(
        for item: DocumentItem, from previous: Int, to index: Int, count: Int,
        libraryName: String, isDuplicate: Bool, isAllLibraries: Bool
    ) -> String? {
        guard previous != index else { return nil }
        let name = isDuplicate ? item.relativePath : item.fileName
        let base = (item.fileName as NSString).deletingPathExtension
        let distinctTitle = ![base, item.fileName].contains { $0.caseInsensitiveCompare(item.title) == .orderedSame }
        let title = distinctTitle ? "\(item.title), " : ""
        let library = isDuplicate || isAllLibraries ? ", in \(libraryName)" : ""
        return "\(title)\(name)\(library), \(index + 1) of \(count)"
    }

    /// Moving the filter highlight leaves the reader open on the previous document.
    static func accessibilitySelection(highlighted: DocumentID?, open: DocumentID?) -> DocumentID? {
        highlighted ?? open
    }

    // MARK: - Header

    private func header(documents: [DocumentItem], selectedIndex: Int?, duplicates: Set<String>, colors: ThemePaletteColors) -> some View {
        let count = documents.count
        return VStack(alignment: .leading, spacing: 8) {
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
                    .paneFocus(.documents, $isFilterFocused)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        guard press.modifiers.intersection([.shift, .control, .option, .command]).isEmpty,
                              let selectedIndex else { return .ignored }
                        let index = M2KeyboardNavigation.movedIndex(
                            current: selectedIndex, delta: press.key == .upArrow ? -1 : 1, count: count
                        )
                        let item = documents[index]
                        keyboardSelection = item.id
                        if let message = Self.selectionAnnouncement(
                            for: item, from: selectedIndex, to: index, count: count,
                            libraryName: store.library(for: item.libraryID)?.displayName ?? "Library",
                            isDuplicate: duplicates.contains(item.fileName.lowercased()),
                            isAllLibraries: store.selectedSidebar == .allLibraries
                        ) {
                            AccessibilityNotification.Announcement(message).post()
                        }
                        return .handled
                    }
                    .onSubmit {
                        // AppKit can end field editing before the submit action runs.
                        guard let id = Self.selection(in: store.visibleDocuments, preferred: keyboardSelection) else { return }
                        isFilterFocused = false
                        store.openDocument(id)
                    }
                    .onKeyPress(.escape) {
                        if store.listFilterQuery.isEmpty { isFilterFocused = false }
                        else { store.listFilterQuery = "" }
                        return .handled
                    }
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

            Text("Choose a folder of Markdown notes or HTML reports. Adding it leaves your files unchanged and keeps agent access off.")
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
    let isOpen: Bool
    let isKeyboardFocused: Bool
    let isAccessibilitySelected: Bool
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
                            isOpen
                                ? colors.accent.swiftUIColor
                                : (item.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                        )
                        .frame(width: 15)
                        .accessibilityHidden(true)

                    Text(item.title)
                        .font(.system(size: 13, weight: isOpen ? .semibold : .medium))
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
                        (isOpen || isKeyboardFocused)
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
        .accessibilityValue(isOpen ? "Currently open" : "")
        .accessibilityAddTraits(isAccessibilitySelected ? .isSelected : [])
    }

    private var rowBackground: Color {
        if isOpen || isKeyboardFocused {
            return colors.selection.swiftUIColor
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.45)
        }
        return Color.clear
    }
}
