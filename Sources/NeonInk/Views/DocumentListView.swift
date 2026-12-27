import Accessibility
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

struct DocumentListView: View {
    @Bindable var store: AppStore
    @FocusState private var isFilterFocused: Bool
    @FocusState private var focusedItem: DocumentID?
    @State private var editedCollection: SavedSearch?
    @State private var focusBeforeEditing: (target: LibraryTarget?, filter: Bool) = (nil, false)
    private var keyboardSelection: DocumentID? {
        get { store.documentsCursor }
        nonmutating set { store.documentsCursor = newValue }
    }

    private var scopeTitle: String {
        switch store.documentScope {
        case .favorites: return "Favorites"
        case .collection: return store.activeCollection?.name ?? "Collections"
        case .allLibraries:
            return "All Libraries"
        case .library(let id):
            return store.libraryLabel(for: id)
        case .folder(let id, let relativePath):
            let label = store.libraryLabel(for: id)
            return store.library(for: id)?.displayName == label ? relativePath : label + " › " + relativePath
        }
    }

    private var selectedOfflineLibrary: LibraryRecord? {
        guard let libID = store.documentScope.libraryID,
              store.offlineLibraryIDs.contains(libID) else {
            return nil
        }
        return store.library(for: libID)
    }

    var body: some View {
        ScrollViewReader { proxy in
            list(proxy: proxy)
        }
        .onAppear { store.checkCollectionDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in store.checkCollectionDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in store.checkCollectionDay() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in store.checkCollectionDay() }
    }

    private func list(proxy: ScrollViewProxy) -> some View {
        let colors = store.activeColors
        let finished = store.finishedCollectionNote
        // Rows include a note whose last task was just checked. It isn't a match.
        let documents = finished == nil ? store.visibleDocuments : store.collectionRows
        let target = store.focusedLibraryItem
        let owner = target?.folder == false ? target?.id : nil
        let selectedID = isFilterFocused && target == nil ? Self.selection(in: documents, preferred: keyboardSelection) : owner
        let accessibilityID = Self.accessibilitySelection(highlighted: selectedID, open: store.noteDrafts.active == nil ? store.currentDocumentID : nil)
        let duplicates = WorkspaceDocumentList.duplicateFileNames(in: documents)
        let isAllLibraries = (store.documentScope.libraryID == nil)

        return VStack(spacing: 0) {
            header(documents: documents, duplicates: duplicates, colors: colors, proxy: proxy)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if !store.noteDrafts.items.isEmpty {
                NoteDraftRows(store: store)
            }
            if store.noteDrafts.active != nil && (documents.isEmpty || selectedOfflineLibrary != nil) {
                Spacer()
            } else if store.libraries.isEmpty {
                noLibrariesEmptyState(colors: colors)
            } else if documents.isEmpty, let search = store.activeCollection {
                CollectionEmptyState(store: store, search: search)
            } else if documents.isEmpty, store.documentScope == .favorites {
                favoritesEmptyState(colors: colors)
            } else if documents.isEmpty, let context = store.folderContext {
                FolderContentsView(store: store, context: context)
                    .id(context.source)
            } else if documents.isEmpty, !store.unlistedFolderContexts.isEmpty {
                UnlistedFolderNotice(store: store, folders: store.unlistedFolderContexts)
            } else if documents.isEmpty || selectedOfflineLibrary != nil, let state = store.restingReader {
                switch state {
                case .scanning, .reconnect:
                    Spacer()
                case .unsaved:
                    if let library = selectedOfflineLibrary {
                        offlineLibraryEmptyState(library: library, colors: colors)
                    } else {
                        noDocumentsEmptyState(colors: colors)
                    }
                default:
                    Text("0 documents")
                        .font(.callout)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(12)
                }
            } else if let offlineLib = selectedOfflineLibrary {
                offlineLibraryEmptyState(library: offlineLib, colors: colors)
            } else if documents.isEmpty {
                noDocumentsEmptyState(colors: colors)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(documents) { item in
                            let libraryName = store.libraryLabel(for: item.libraryID)

                            DocumentRowView(
                                item: item,
                                libraryName: libraryName,
                                showsFavorite: store.documentScope != .favorites && store.isFavorite(item.id),
                                isOpen: store.noteDrafts.active == nil && store.currentDocumentID == item.id && (!item.isCloudOnly || store.loadedDocument?.id == item.id),
                                isKeyboardFocused: selectedID == item.id,
                                isAccessibilitySelected: accessibilityID == item.id,
                                locations: store.documentLocations,
                                showLibrary: isAllLibraries,
                                query: store.listFilterQuery,
                                isFinished: item.id == finished,
                                colors: colors
                            ) {
                                isFilterFocused = false
                                focusedItem = item.id
                                keyboardSelection = item.id
                                store.openDocument(item.id)
                                store.setItemFocus(LibraryTarget(id: item.id, folder: false), active: true)
                            }
                            .libraryItem(store, id: item.id, focused: focusedItem == item.id)
                            .focused($focusedItem, equals: item.id)
                            .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
                                guard let request, !request.folder, request.id == item.id else { return }
                                focusedItem = item.id
                                keyboardSelection = item.id
                                store.setItemFocus(request, active: true)
                                store.itemFeedback.focusRequest = nil
                            }
                            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                                moveSelection(press, in: documents, from: item.id, duplicates: duplicates, proxy: proxy)
                            }
                            .onKeyPress(keys: [.return, .space]) { press in
                                guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                                guard store.focusedLibraryItem?.id == item.id else { return .ignored }
                                store.openDocument(item.id)
                                store.setItemFocus(LibraryTarget(id: item.id, folder: false), active: true)
                                return .handled
                            }
                            .id(item.id)
                        }
                    }
                    .padding(10)

                    if let finished, documents.count == 1 {
                        FinishedCollectionNotice(name: store.documentLocations.title(finished), colors: colors)
                    }
                }
                .onChange(of: selectedID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: store.currentDocumentID, initial: true) { _, id in
                    if let id, selectedID == nil { proxy.scrollTo(id) }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let receipt = store.itemFeedback.receipt { ItemReceiptView(store: store, receipt: receipt) }
        }
        .background(colors.listBackground.swiftUIColor)
        .sheet(item: $editedCollection, onDismiss: resumeAfterEditing) { CollectionEditor(store: store, draft: $0, original: $0) }
        .onChange(of: store.itemFeedback.generation) { _, _ in
            if focusedItem != store.focusedLibraryItem?.id { focusedItem = nil }
        }
        .onChange(of: store.activeCollection != nil && owner != nil && !documents.contains { $0.id == owner }) { _, hidden in
            if hidden { store.invalidateItemFocus() }
        }
        .onChange(of: focusedItem) { _, id in
            if let id { keyboardSelection = id }
        }
        .onChange(of: store.itemFeedback.highlight) { _, item in
            if let item, !item.folder { proxy.scrollTo(item.id) }
        }
        .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
            if let request, !request.folder { proxy.scrollTo(request.id) }
        }
        .onDisappear { store.itemFeedback.filterFocused = false }
        .onChange(of: documents.first?.id, initial: true) { _, first in
            if let first, store.focusFirstResultIn == first.libraryID {
                store.focusFirstResultIn = nil
                keyboardSelection = first
                isFilterFocused = true
            }
        }
        .onChange(of: isFilterFocused) { _, focused in
            store.itemFeedback.filterFocused = focused
            if focused {
                store.focusedLibraryItem = nil
                store.focusedCollection = nil
            }
            if focused && keyboardSelection == nil {
                keyboardSelection = store.listFilterQuery.isEmpty ? store.currentDocumentID : nil
            }
        }
        .onChange(of: documents.map(\.id)) { old, new in
            guard let current = keyboardSelection, !new.contains(current), let index = old.firstIndex(of: current) else { return }
            keyboardSelection = new.isEmpty ? nil : new[min(index, new.count - 1)]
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

    static func rowAccessibilityLabel(for item: DocumentItem, libraryName: String, finished: Bool = false) -> String {
        (finished ? "All tasks done, " : "") + "\(item.fileName), \(M2FormatIcons.accessibleDescription(for: item.format)), in \(libraryName), path \(item.relativePath)"
            + (item.isCloudOnly ? ", in iCloud" : "")
    }

    static func rowAccessibilityHint(for item: DocumentItem) -> String {
        item.isCloudOnly ? "Download and open" : "Open document in the reader"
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
        let cloud = item.isCloudOnly ? ", in iCloud" : ""
        return "\(title)\(name)\(library)\(cloud), \(index + 1) of \(count)"
    }

    /// Moving the filter highlight leaves the reader open on the previous document.
    static func accessibilitySelection(highlighted: DocumentID?, open: DocumentID?) -> DocumentID? {
        highlighted ?? open
    }

    static func arrowIndex(in documents: [DocumentItem], from id: DocumentID?, key: KeyEquivalent, modifiers: EventModifiers) -> Int? {
        guard modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return nil }
        return selectionIndex(in: documents, preferred: id, movingBy: key == .upArrow ? -1 : 1)
    }

    private func moveSelection(_ press: KeyPress, in documents: [DocumentItem], from id: DocumentID?, duplicates: Set<String>, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let previous = Self.selectionIndex(in: documents, preferred: id),
              let index = Self.arrowIndex(in: documents, from: id, key: press.key, modifiers: press.modifiers) else { return .ignored }
        let item = documents[index]
        keyboardSelection = item.id
        let fromFilter = isFilterFocused
        if !fromFilter || store.listFilterQuery.isEmpty {
            let previousTarget = store.focusedLibraryItem
            let generation = store.itemFeedback.generation
            // The next lazy row may need to be mounted before SwiftUI can focus it.
            proxy.scrollTo(item.id)
            Task { @MainActor in
                await Task.yield()
                guard generation == store.itemFeedback.generation, keyboardSelection == item.id, store.focusedLibraryItem == previousTarget,
                      fromFilter ? isFilterFocused : (focusedItem == nil || focusedItem == id) else { return }
                focusedItem = item.id
                store.setItemFocus(LibraryTarget(id: item.id, folder: false), active: true)
            }
        }
        if let message = Self.selectionAnnouncement(
            for: item, from: previous, to: index, count: documents.count,
            libraryName: store.libraryLabel(for: item.libraryID),
            isDuplicate: duplicates.contains(item.fileName.lowercased()),
            isAllLibraries: store.documentScope.libraryID == nil
        ) {
            AccessibilityNotification.Announcement(message).post()
        }
        return .handled
    }

    // MARK: - Header

    private func editCollection(_ search: SavedSearch) {
        focusBeforeEditing = (store.focusedLibraryItem, isFilterFocused)
        // Keep item shortcuts such as Move to Trash away from the sheet's text fields.
        store.pendingFolderFocus?.cancel()
        store.focusedLibraryItem = nil
        store.focusedCollection = nil
        editedCollection = search
    }

    private func resumeAfterEditing() {
        let (target, filter) = focusBeforeEditing
        focusBeforeEditing = (nil, false)
        if filter {
            isFilterFocused = true
        } else if let target, !target.folder, store.collectionRows.contains(where: { $0.id == target.id }) {
            focusedItem = target.id
            store.setItemFocus(target, active: true)
        }
    }

    private func header(documents: [DocumentItem], duplicates: Set<String>, colors: ThemePaletteColors, proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(scopeTitle)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if !documents.isEmpty || store.noteDrafts.active != nil || !store.listFilterQuery.isEmpty {
                    Button("New Note", systemImage: "square.and.pencil") { store.beginCreation(.note) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("New Note (⌘N)")
                        .disabled(store.creation != nil || store.organizingItem)
                }
            }

            if let search = store.activeCollection, case .collection = store.documentScope {
                CollectionRuleButton(store: store, search: search, colors: colors) { editCollection(search) }
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                TextField("Filter names and paths", text: $store.listFilterQuery)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .paneFocus(.documents, $isFilterFocused)
                    .focusedValue(\.nameFilterActive, true)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        moveSelection(press, in: documents, from: keyboardSelection, duplicates: duplicates, proxy: proxy)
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
                    .accessibilityLabel("Filter names and paths")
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

    private func favoritesEmptyState(colors: ThemePaletteColors) -> some View {
        let filtered = !store.listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let offline = store.favorites.keys.contains { store.offlineLibraryIDs.contains($0.libraryID) }
        let scanning = store.favorites.keys.contains { store.scanningLibraryIDs.contains($0.libraryID) }
        let hidden = !store.favorites.isEmpty
        return VStack(spacing: 10) {
            Image(systemName: "star").font(.system(size: 28, weight: .light)).accessibilityHidden(true)
            Text(filtered ? "No favorites match" : hidden ? "No favorites available" : "No favorites yet")
                .font(.headline).foregroundStyle(colors.text.swiftUIColor)
            if filtered {
                Button("Clear Filter") { store.listFilterQuery = "" }
            } else if scanning {
                ProgressView("Checking libraries…").controlSize(.small)
            } else {
                Text(offline ? "Reconnect your libraries to see their favorites." : hidden ? "Check your library exclusions and folder availability." : "Click the star beside a document’s title or press ⌘D to keep it here.")
                    .font(.callout).frame(maxWidth: 220)
                Button("Browse All Libraries") { store.selectSidebar(.allLibraries) }
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(colors.mutedText.swiftUIColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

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

            Text("Choose a folder of Markdown or HTML files. Adding it leaves your files unchanged and keeps agent access off.")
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

            Text("“\(store.libraryLabel(for: library.id))” is offline")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .multilineTextAlignment(.center)

            Text("Neon Ink can’t reach \(library.rootPath). Connect the drive or choose the folder again.")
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
            .accessibilityLabel("Reconnect \(store.libraryLabel(for: library.id))")

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func noDocumentsEmptyState(colors: ThemePaletteColors) -> some View {
        let hasFilter = !store.listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let location = store.documentListLocation
        return VStack(spacing: 10) {
            Spacer()

            Image(systemName: hasFilter ? "line.3.horizontal.decrease.circle" : "doc.text.magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(hasFilter ? "No filenames match" : "No Markdown or HTML files in \(location)")
                .multilineTextAlignment(.center)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            if hasFilter {
                FilterSearchAction(store: store)
            } else {
                Text("Add a Markdown or HTML file to see it here.")
                    .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
            }

            if !hasFilter, store.canBeginCreation {
                Button("New Note") { store.beginCreation(.note) }
                    .buttonStyle(.borderedProminent).disabled(store.creation != nil)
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
    let showsFavorite: Bool
    let isOpen: Bool
    let isKeyboardFocused: Bool
    let isAccessibilitySelected: Bool
    let locations: DocumentLocations
    let showLibrary: Bool
    let query: String
    let isFinished: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let selected = isOpen
        let detail = locations.subtitle(item.id, library: showLibrary ? libraryName : nil)
        Button(action: onSelect) {
            HStack(spacing: 9) {
                if isFinished { Image(systemName: "checkmark.circle").foregroundStyle(colors.accent.swiftUIColor).accessibilityHidden(true) }
                if item.format == .html { HTMLFileIcon() }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        MatchedName(name: locations.title(item.id), query: query)
                            .font(.body.weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if showsFavorite {
                            Image(systemName: "star.fill").font(.caption)
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .accessibilityHidden(true)
                        }
                        if item.isCloudOnly {
                            Image(systemName: "icloud.and.arrow.down")
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .accessibilityHidden(true)
                        }
                        if isOpen {
                            Text("Open").font(.caption.weight(.semibold)).fixedSize()
                        }
                    }
                    MatchedName(name: isFinished ? "All tasks done" : detail, query: query)
                        .font(.callout)
                        .foregroundStyle(selected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.rowBackground(selected: selected, hovered: isHovered),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if isKeyboardFocused { RoundedRectangle(cornerRadius: 8).strokeBorder(colors.accent.swiftUIColor, lineWidth: 2) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(libraryName) › \(item.relativePath)" + (item.isCloudOnly ? " · Download from iCloud to open" : ""))
        .accessibilityLabel(DocumentListView.rowAccessibilityLabel(for: item, libraryName: libraryName, finished: isFinished))
        .accessibilityHint(DocumentListView.rowAccessibilityHint(for: item))
        .accessibilityAddTraits(isAccessibilitySelected ? .isSelected : [])
    }
}
