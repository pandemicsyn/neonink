import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct SidebarView: View {
    @Bindable var store: AppStore

    @State private var hoveredLibrary: UUID?
    @State private var openMenu: UUID?
    @FocusState private var focus: SidebarRowFocus<UUID>?

    static func documentCountLabel(_ count: Int) -> String {
        count == 1 ? "1 document" : "\(count) documents"
    }

    var body: some View {
        let colors = store.activeColors
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
                        allLibrariesRow(colors: colors)
                            .padding(.top, 8)

                        let favoritesSelected = store.middlePane == .documents && store.documentScope == .favorites
                        SidebarSelectableRow(isSelected: favoritesSelected, colors: colors, action: { store.selectSidebar(.favorites) }) {
                            SidebarRowContent(symbol: "star", title: "Favorites", isSelected: favoritesSelected, colors: colors)
                        }
                        .accessibilityLabel("Favorites")
                        .accessibilityHint("Browse starred documents across libraries")

                        searchRow(colors: colors)

                        SidebarSelectableRow(isSelected: false, colors: colors, action: { store.showsTagBrowser = true }) {
                            SidebarRowContent(symbol: "tag", title: "Browse tags", colors: colors)
                        }

                        if store.showsInboxRow {
                            reviewInboxRow(colors: colors)
                        }

                        recentlyChangedRow(colors: colors)

                        if !store.savedSearches.isEmpty {
                            sectionHeader("Collections", colors: colors).padding(.top, SidebarMetrics.sectionSpacing)
                            ForEach(store.savedSearches) { CollectionRow(store: store, search: $0) }
                        }

                        HStack {
                            sectionHeader("Libraries", colors: colors)
                            Spacer()
                            Menu {
                                Button("Choose Folder…", systemImage: "folder") { store.presentAddLibraryPanel() }
                                Button("Open Obsidian Vault…", systemImage: "folder.badge.plus") { store.showsVaultImport = true }
                                Button("Import from Bear…", systemImage: "square.and.arrow.down") { store.showsBearImport = true }
                            } label: {
                                Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .help("Add Library · Choose Folder (⇧⌘O)")
                            .accessibilityLabel("Add Library")
                        }.padding(.trailing, SidebarMetrics.menuInset)
                            .padding(.top, SidebarMetrics.sectionSpacing)

                        if store.libraries.isEmpty {
                            emptyLibrariesHint(colors: colors)
                        } else {
                            ForEach(store.libraries) { library in
                                libraryRowBlock(library: library, colors: colors)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .modifier(SidebarFolderDrag(store: store))
                .onChange(of: store.itemFeedback.highlight) { _, target in
                    if let target, target.folder { proxy.scrollTo(target.id) }
                }
                .onChange(of: store.itemFeedback.focusRequest) { _, target in
                    if let target, target.folder { proxy.scrollTo(target.id) }
                }
                .onChange(of: store.vaultFolderReveal) { _, target in
                    guard let target else { return }
                    proxy.scrollTo(target)
                    store.vaultFolderReveal = nil
                }
                .onChange(of: store.creation?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }

            if store.middlePane != .documents, let receipt = store.itemFeedback.receipt {
                ItemReceiptView(store: store, receipt: receipt)
            }

            UnavailableFolderParent(store: store)
            if store.availableUpdate != nil || store.shouldShowWhatsNewSidebarEntry {
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)

                VStack(spacing: 6) {
                    if let availableUpdate = store.availableUpdate {
                        updateAvailableRow(update: availableUpdate, colors: colors)
                    }

                    if store.shouldShowWhatsNewSidebarEntry {
                        whatsNewRow(colors: colors)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer(colors: colors)
        }
        .background(colors.sidebarBackground.swiftUIColor)
    }

    struct RemovalConfirmationState: Equatable, Sendable {
        let library: LibraryRecord
        let hasActiveEdits: Bool
        let message: String
    }

    static func removalConfirmationState(
        for library: LibraryRecord,
        blocker: AppEditorController.LibraryRemovalBlocker?,
        label: String? = nil
    ) -> RemovalConfirmationState {
        let hasActiveEdits = (blocker != nil)
        return RemovalConfirmationState(
            library: library,
            hasActiveEdits: hasActiveEdits,
            message: removalConfirmationMessage(
                for: label ?? library.displayName,
                hasActiveEdits: hasActiveEdits
            )
        )
    }

    static func removalConfirmationMessage(
        for libraryName: String,
        hasActiveEdits: Bool = false
    ) -> String {
        let base = "Removing “\(libraryName)” permanently deletes its local data in Neon Ink, including unsaved changes, private notes, shared comments and approvals. Your files and folders stay unchanged."
        guard hasActiveEdits else { return base }
        return "\(base) Save or discard your edits and let any save in progress finish before removing this library."
    }

    // MARK: - Header & Footer

    private func updateAvailableRow(
        update: AvailableUpdateReminder,
        colors: ThemePaletteColors
    ) -> some View {
        let version = update.displayVersionLabel
        return Button {
            store.openAvailableUpdate()
        } label: {
            releaseLabel(Text(update.sidebarTitle), symbol: "arrow.down.circle", version: version, colors: colors)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.accent.swiftUIColor.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(colors.accent.swiftUIColor.opacity(0.24), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(version.isEmpty ? "View release notes and install the update" : "View release notes and install Neon Ink \(version)")
        .accessibilityLabel(version.isEmpty ? "Update available" : "Update available, \(version)")
        .accessibilityHint("View release notes and install the update")
        .accessibilityIdentifier("sidebar.updateAvailable")
    }

    private func releaseLabel(_ title: Text, symbol: String, version: String, colors: ThemePaletteColors) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .frame(width: 16)
                .accessibilityHidden(true)

            title
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .layoutPriority(1)

            SidebarTrailing(minWidth: 0) {
                Text(version)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
        }
    }

    private func whatsNewRow(colors: ThemePaletteColors) -> some View {
        let version = store.whatsNewVersionDisplayLabel ?? ""
        return HStack(spacing: 6) {
            Button {
                store.openWhatsNew()
            } label: {
                releaseLabel(Text("What’s New"), symbol: "sparkles", version: version, colors: colors)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(version.isEmpty ? "Read release notes in the Markdown reader" : "Read what changed in Neon Ink \(version)")
            .accessibilityLabel(version.isEmpty ? "What’s New" : "What’s New in \(version)")
            .accessibilityHint("Open release notes in the Markdown reader")
            .accessibilityIdentifier("sidebar.whatsNew")

            Button {
                store.dismissWhatsNewSidebarEntry()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss What’s New for this version")
            .accessibilityLabel("Dismiss What’s New")
            .accessibilityIdentifier("sidebar.whatsNew.dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func footer(colors: ThemePaletteColors) -> some View {
        HStack(spacing: 0) {
            Button {
                store.requestsAppearanceSettings = true
            } label: {
                // Same columns as the rows above, without their space for a menu.
                HStack(spacing: SidebarMetrics.nameSpacing) {
                    Image(systemName: "paintpalette")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: SidebarMetrics.iconWidth)
                    Text("Appearance")
                        .font(.system(size: 13))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                }
                .padding(.leading, SidebarMetrics.gutter)
                .frame(maxWidth: .infinity, minHeight: SidebarMetrics.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose themes in Appearance")
            .accessibilityLabel("Appearance")
            .accessibilityHint("Choose light and dark themes or customize the palette")

            Button {
                store.quickOpen()
            } label: {
                Text("⌘K").sidebarDetail(colors)
                    .padding(.horizontal, SidebarMetrics.trailingInset)
                    .frame(height: SidebarMetrics.rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Open (⌘K)")
            .accessibilityLabel("Quick Open")
            .accessibilityHint("Find notes, actions and settings")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    // MARK: - Rows

    private func allLibrariesRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.middlePane == .documents && store.documentScope == .allLibraries
        let totalDocumentCount = store.connectedDocumentCount

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectSidebar(.allLibraries) }
        ) {
            SidebarRowContent(symbol: "books.vertical", title: "All Libraries", isSelected: isSelected, colors: colors) {
                Text("\(totalDocumentCount)").sidebarDetail(colors)
            }
        }
        .accessibilityLabel("All Libraries, \(Self.documentCountLabel(totalDocumentCount))")
        .accessibilityHint("Show documents across every library")
    }

    private func searchRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.isSearchSelected

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectSearch() }
        ) {
            SidebarRowContent(symbol: "text.magnifyingglass", title: "Search text", isSelected: isSelected, colors: colors) {
                Text("⌥⌘F").sidebarDetail(colors)
            }
        }
        .accessibilityLabel("Search text")
        .accessibilityHint("Search titles, headings and paragraphs (⌥⌘F)")
    }

    private func reviewInboxRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.isReviewInboxSelected
        let status = store.inboxSidebarStatus

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectReviewInbox() }
        ) {
            SidebarRowContent(symbol: "tray.full", title: "Inbox", isSelected: isSelected, colors: colors) {
                if let badge = status.badge { Text("\(badge)").sidebarDetail(colors) }
            }
        }
        .accessibilityLabel(status.accessibilityLabel)
        .accessibilityHint("See files agents sent for review")
    }

    private func recentlyChangedRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.isRecentlyChangedSelected

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectRecentlyChanged() }
        ) {
            SidebarRowContent(symbol: "clock", title: "Changes", isSelected: isSelected, colors: colors)
        }
        .accessibilityLabel("Changes")
        .accessibilityHint("Browse file changes and agent edits, newest first")
    }

    private func sectionHeader(_ title: String, colors: ThemePaletteColors) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .padding(.leading, SidebarMetrics.gutter + 1)
            .frame(height: 22)
            .accessibilityAddTraits(.isHeader)
    }

    private func emptyLibrariesHint(colors: ThemePaletteColors) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No libraries added yet.")
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Text("Choose a folder to read its Markdown and HTML files.")
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, SidebarMetrics.gutter + 1)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func libraryRowBlock(
        library: LibraryRecord,
        colors: ThemePaletteColors
    ) -> some View {
        let label = store.libraryLabel(for: library.id)
        let isSelected = store.middlePane == .documents && store.documentScope == .library(library.id)
        let isOffline = store.offlineLibraryIDs.contains(library.id)
        let cloud = store.latestSnapshotsByLibrary[library.id]?.isICloudDrive == true
        let pending = store.latestSnapshotsByLibrary[library.id]?.unlistedFolders.isEmpty == false && store.documentsByLibrary[library.id]?.isEmpty == true
        let isScanning = store.scanningLibraryIDs.contains(library.id)
        let progress = store.indexingProgress(for: library.id)
        let folders = store.folderTreesByLibrary[library.id] ?? []
        let hasFolders = !folders.isEmpty
        let isExpanded = store.expandedLibraryIDs.contains(library.id) || store.editingUnder(library.id, path: "")
        let docCount = store.documentsByLibrary[library.id]?.count ?? 0
        let access = store.libraryAgentAccess(for: library.id)
        let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: ""), folder: true)
        // The store can keep its target when SwiftUI’s focus clears.
        let showsMenu = hoveredLibrary == library.id || openMenu == library.id
            || (store.itemFeedback.showsFocus && (store.focusedLibraryItem == target || focus?.id == library.id))

        VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: {
                    focus = .row(library.id)
                    store.selectFolderRow(DocumentID(libraryID: library.id, relativePath: ""))
                }
            ) {
                SidebarRowContent(
                    symbol: library.isSample ? "mountain.2" : cloud ? "icloud" : "folder",
                    title: library.displayName,
                    place: library.isSample ? "Sample" : Self.libraryContext(name: library.displayName, label: label),
                    isSelected: isSelected,
                    dimmed: isOffline,
                    hidesTrailing: showsMenu,
                    colors: colors
                ) {
                    if hasFolders {
                        SidebarDisclosure(isExpanded: isExpanded, name: label, colors: colors) { toggleLibraryExpanded(library.id) }
                    }
                } trailing: {
                    if isOffline {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.sidebarBackground.warningText.swiftUIColor)
                            .frame(width: 14)
                            .accessibilityHidden(true)
                    } else if let progress {
                        Circle()
                            .stroke(colors.mutedText.swiftUIColor.opacity(0.25), lineWidth: 2)
                            .overlay {
                                Circle()
                                    .trim(from: 0, to: progress.fraction)
                                    .stroke(colors.accent.swiftUIColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                            }
                            .frame(width: 12, height: 12)
                            .padding(1)
                            .help("Updating search · \(progress.countLabel)")
                            .accessibilityHidden(true)
                    } else if isScanning {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("Scanning \(label)")
                    } else if pending {
                        Text("…").sidebarDetail(colors).help("Contents not listed yet")
                    } else {
                        Text("\(docCount)").sidebarDetail(colors)
                    }
                }
            }
            .accessibilityLabel(
                (isOffline
                    ? "\(label), Offline library"
                    : "\(label), \(pending ? "Contents not listed yet" : Self.documentCountLabel(docCount))")
                    + (cloud ? ", iCloud Drive" : "") + ", " + access.spoken + (progress.map { ", Updating search, \($0.countLabel)" } ?? "")
            )
            .help((isOffline ? "Offline\n" : "") + (cloud ? "iCloud Drive\n" : "") + library.rootPath)
            .accessibilityHint(library.isSample ? "Browse the sample notes" : label == library.displayName ? "Select to browse documents in \(label)" : "Browse \(library.rootPath)")
            .libraryItem(store, id: DocumentID(libraryID: library.id, relativePath: ""), folder: true, focused: focus == .row(library.id))
            .focused($focus, equals: .row(library.id))
            .onChange(of: isSelected) { _, selected in
                // A click on another row can leave focus here.
                if !selected, focus == .row(library.id) { focus = nil }
            }
            .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
                guard let request, request.root, request.id.libraryID == library.id else { return }
                focus = .row(library.id)
                store.setItemFocus(request, active: true)
                store.itemFeedback.focusRequest = nil
            }
            .id(DocumentID(libraryID: library.id, relativePath: ""))
            .accessibilityActions {
                if library.isSample {
                    LibraryActions(store: store, library: library)
                } else {
                    CreationActions(store: store, destination: .library(library.id))
                    Button("Agent Access…") { store.openSharingSettings(for: library.id) }
                    if isOffline || access.folderBlocked {
                        Button("Reconnect Folder…") { store.presentReconnectPanel(for: library.id) }
                    }
                }
            }
            .overlay(alignment: .trailing) {
                if showsMenu {
                    SidebarRowMenu(label: "Manage \(label)", colors: colors, opened: { opened in
                        if opened { openMenu = library.id }
                        else if openMenu == library.id { openMenu = nil }
                    }) { LibraryActions(store: store, library: library) }
                        .focused($focus, equals: .menu(library.id))
                }
            }
            .onHover { hovering in
                if hovering { hoveredLibrary = library.id }
                else if hoveredLibrary == library.id { hoveredLibrary = nil }
            }

            InlineFolderRow(store: store, libraryID: library.id, path: "", depth: 1)
            if hasFolders && isExpanded {
                ForEach(folders) { folder in
                    FolderTreeNodeView(
                        node: folder,
                        depth: 1,
                        store: store,
                        expandedFolderIDs: $store.expandedFolderIDs,
                        colors: colors
                    )
                }
            }
        }
    }

    /// Use the same shortest distinguishing path as the draft destination.
    /// Keep the familiar name first, even when the user gave a library an alias.
    static func libraryContext(name: String, label: String) -> String? {
        guard label != name else { return nil }
        let suffix = "/" + name
        return label.hasSuffix(suffix) ? String(label.dropLast(suffix.count)) : label
    }

    private func toggleLibraryExpanded(_ id: UUID) {
        if store.expandedLibraryIDs.contains(id) {
            store.expandedLibraryIDs.remove(id)
        } else {
            store.expandedLibraryIDs.insert(id)
        }
    }
}

private struct FolderTreeNodeView: View {
    @State private var hovered = false
    @State private var menuOpen = false
    @FocusState private var focus: SidebarRowFocus<String>?
    let node: FolderNode
    let depth: Int
    let store: AppStore
    @Binding var expandedFolderIDs: Set<String>
    let colors: ThemePaletteColors

    var body: some View {
        let isSelected = store.middlePane == .documents && store.documentScope == .folder(libraryID: node.libraryID, relativePath: node.relativePath)
        let pending = node.documentCount == 0 && store.latestSnapshotsByLibrary[node.libraryID]?.unlistedFolders.contains(where: {
            $0 == node.relativePath || LibraryFileSystem.pathSuffix($0, afterFolderPrefix: node.relativePath + "/") != nil
        }) == true
        let offline = store.offlineLibraryIDs.contains(node.libraryID)
        let hasChildren = !node.children.isEmpty
        let isExpanded = expandedFolderIDs.contains(node.id) || store.editingUnder(node.libraryID, path: node.relativePath)
        let target = LibraryTarget(id: DocumentID(libraryID: node.libraryID, relativePath: node.relativePath), folder: true)
        let destination = SidebarSelection.folder(libraryID: node.libraryID, relativePath: node.relativePath)
        let showsMenu = hovered || menuOpen || (store.itemFeedback.showsFocus && (store.focusedLibraryItem == target || focus != nil))

        VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: {
                    focus = .row(node.id)
                    store.selectFolderRow(DocumentID(libraryID: node.libraryID, relativePath: node.relativePath))
                }
            ) {
                SidebarRowContent(
                    symbol: "folder",
                    title: node.name,
                    fontSize: 12,
                    indent: SidebarMetrics.indent(depth: depth),
                    isSelected: isSelected,
                    dimmed: offline,
                    hidesTrailing: showsMenu,
                    colors: colors
                ) {
                    if hasChildren {
                        SidebarDisclosure(isExpanded: isExpanded, name: "folder \(node.name)", colors: colors) {
                            if isExpanded {
                                expandedFolderIDs.remove(node.id)
                            } else {
                                expandedFolderIDs.insert(node.id)
                            }
                        }
                    }
                } trailing: {
                    if pending, !offline {
                        Text("…").sidebarDetail(colors).help("Contents not listed yet")
                    } else if !offline {
                        Text("\(node.documentCount)").sidebarDetail(colors).help(SidebarView.documentCountLabel(node.documentCount))
                    }
                }
            }
            .accessibilityLabel("Folder \(node.name), \(offline ? "Offline" : pending ? "Contents not listed yet" : SidebarView.documentCountLabel(node.documentCount))")
            .libraryItem(store, id: DocumentID(libraryID: node.libraryID, relativePath: node.relativePath), folder: true, focused: focus == .row(node.id))
            .focused($focus, equals: .row(node.id))
            .onChange(of: isSelected) { _, selected in
                // A click on another row can leave focus here.
                if !selected, focus == .row(node.id) { focus = nil }
            }
            .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
                guard let request, request.folder, request.id.libraryID == node.libraryID,
                      request.id.relativePath == node.relativePath else { return }
                focus = .row(node.id)
                store.setItemFocus(request, active: true)
                store.itemFeedback.focusRequest = nil
            }
            .id(DocumentID(libraryID: node.libraryID, relativePath: node.relativePath))
            .help(node.relativePath)
            .accessibilityHint("Filter document list to \(node.relativePath)")
            .accessibilityActions { CreationActions(store: store, destination: destination) }
            .overlay(alignment: .trailing) {
                if showsMenu {
                    SidebarRowMenu(label: "Manage \(node.name)", colors: colors, opened: { menuOpen = $0 }) {
                        CreationActions(store: store, destination: destination)
                        Divider()
                        LibraryItemActions(store: store, target: target, showsShortcuts: false)
                    }
                    .focused($focus, equals: .menu(node.id))
                }
            }
            .onHover { hovered = $0 }
            InlineFolderRow(store: store, libraryID: node.libraryID, path: node.relativePath, depth: depth + 1)
            if hasChildren && isExpanded {
                ForEach(node.children) { child in
                    FolderTreeNodeView(
                        node: child,
                        depth: depth + 1,
                        store: store,
                        expandedFolderIDs: $expandedFolderIDs,
                        colors: colors
                    )
                }
            }
        }
    }
}

/// Moving from a row to its menu keeps the menu on screen.
enum SidebarRowFocus<ID: Hashable>: Hashable {
    case row(ID), menu(ID)

    var id: ID {
        switch self {
        case .row(let id), .menu(let id): id
        }
    }
}

/// Every sidebar row shares one height, one icon column and one name column.
enum SidebarMetrics {
    static let rowHeight: CGFloat = 28
    static let rowSpacing: CGFloat = 2
    static let sectionSpacing: CGFloat = 5
    /// Holds the disclosure arrow, so rows without one still line up.
    static let gutter: CGFloat = 16
    static let iconWidth: CGFloat = 16
    static let nameSpacing: CGFloat = 6
    static let trailingInset: CGFloat = 10
    static let menuWidth: CGFloat = 22
    static let menuInset: CGFloat = 6

    /// Stop indenting early enough to leave room for a name in a narrow sidebar.
    static func indent(depth: Int) -> CGFloat { min(CGFloat(depth) * 12, 48) }
}

struct SidebarRowContent<Leading: View, Trailing: View>: View {
    let symbol: String
    let title: String
    /// Tells libraries with the same name apart.
    var place: String?
    var fontSize: CGFloat = 13
    var indent: CGFloat = 0
    var isSelected = false
    var dimmed = false
    var hidesTrailing = false
    let colors: ThemePaletteColors
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.overlay { leading() }.frame(width: SidebarMetrics.gutter)

            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected && !dimmed ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                .frame(width: SidebarMetrics.iconWidth)
                .accessibilityHidden(true)

            SidebarNameLayout {
                Text(title)
                    .font(.system(size: fontSize))
                    .foregroundStyle(dimmed && !isSelected ? colors.mutedText.swiftUIColor : colors.text.swiftUIColor)
                if let place {
                    Text(place)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, SidebarMetrics.nameSpacing)
            .layoutPriority(1)

            SidebarTrailing(content: trailing).opacity(hidesTrailing ? 0 : 1)
        }
        .padding(.leading, indent)
        .padding(.trailing, SidebarMetrics.trailingInset)
        .frame(height: SidebarMetrics.rowHeight)
    }
}

extension SidebarRowContent where Leading == EmptyView {
    init(symbol: String, title: String, isSelected: Bool = false, colors: ThemePaletteColors, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(symbol: symbol, title: title, isSelected: isSelected, colors: colors, leading: { EmptyView() }, trailing: trailing)
    }
}

extension SidebarRowContent where Leading == EmptyView, Trailing == EmptyView {
    init(symbol: String, title: String, isSelected: Bool = false, colors: ThemePaletteColors) {
        self.init(symbol: symbol, title: title, isSelected: isSelected, colors: colors, trailing: { EmptyView() })
    }
}

private struct SidebarDisclosure: View {
    let isExpanded: Bool
    let name: String
    let colors: ThemePaletteColors
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .frame(width: SidebarMetrics.gutter, height: SidebarMetrics.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse \(name)" : "Expand \(name)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }
}

/// Puts a library’s location after its name. The location shortens first, but
/// keeps enough room to tell two long names apart.
struct SidebarNameLayout: Layout {
    private static let spacing: CGFloat = 8
    private static let minimumPlaceWidth: CGFloat = 36

    private func widths(_ available: CGFloat?, _ subviews: Subviews) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        guard let available, available.isFinite else { return ideal }
        guard ideal.count == 2 else { return ideal.map { min($0, max(available, 0)) } }
        let room = max(available - Self.spacing, 0)
        let place = min(ideal[1], max(room - ideal[0], min(Self.minimumPlaceWidth, room / 2)))
        return [min(ideal[0], room - place), place]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let widths = widths(proposal.width, subviews)
        let height = zip(subviews, widths).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: widths.reduce(0, +) + (widths.count == 2 ? Self.spacing : 0), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let proposals = widths(bounds.width, subviews).map { ProposedViewSize(width: $0, height: nil) }
        let baselines = zip(subviews, proposals).map { $0.dimensions(in: $1)[VerticalAlignment.firstTextBaseline] }
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: x, y: bounds.minY + baselines[0] - baselines[index]), anchor: .topLeading, proposal: proposals[index])
            x += (proposals[index].width ?? 0) + Self.spacing
        }
    }
}

extension Text {
    /// Counts and shortcuts at the end of a row.
    func sidebarDetail(_ colors: ThemePaletteColors) -> some View {
        font(.system(size: 11)).monospacedDigit().foregroundStyle(colors.mutedText.swiftUIColor).lineLimit(1)
    }
}

/// Holds a row’s count or status. Give the name layout priority so a count that
/// doesn’t fit disappears before the name shortens. The menu needs `minWidth`, so
/// that space stays reserved and the name keeps its width when the menu appears.
struct SidebarTrailing<Content: View>: View {
    var minWidth = SidebarMetrics.menuWidth + SidebarMetrics.menuInset - SidebarMetrics.trailingInset
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { content() }.fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .trailing)
    }
}

/// Overlays a row’s trailing space, so opening it never resizes the row.
struct SidebarRowMenu<Actions: View>: View {
    let label: String
    let colors: ThemePaletteColors
    /// The pointer leaves the row to reach the open menu. Keep the button until a choice is made.
    let opened: (Bool) -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        Menu(content: actions) {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(colors.text.swiftUIColor)
        .fixedSize()
        .frame(width: SidebarMetrics.menuWidth, height: 22)
        .background { SidebarMenuTracking(opened: opened) }
        .padding(.trailing, SidebarMetrics.menuInset)
        .onDisappear { opened(false) }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Reports when this row’s own menu opens. AppKit posts these notifications for every menu in the app.
private struct SidebarMenuTracking: NSViewRepresentable {
    let opened: (Bool) -> Void

    final class Probe: NSView {
        var opened: (Bool) -> Void = { _ in }
        private var tracked: NSMenu?

        override init(frame: NSRect) {
            super.init(frame: frame)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(began), name: NSMenu.didBeginTrackingNotification, object: nil)
            center.addObserver(self, selector: #selector(ended), name: NSMenu.didEndTrackingNotification, object: nil)
        }

        @available(*, unavailable) required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func began(_ notification: Notification) {
            guard let menu = notification.object as? NSMenu, let root = window?.contentView else { return }
            let center = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
            func owns(_ view: NSView) -> Bool {
                if let button = view as? NSPopUpButton, button.menu === menu { return button.convert(button.bounds, to: nil).contains(center) }
                return view.subviews.contains(where: owns)
            }
            guard owns(root) else { return }
            tracked = menu
            opened(true)
        }

        @objc private func ended(_ notification: Notification) {
            guard let tracked, notification.object as? NSMenu === tracked else { return }
            self.tracked = nil
            // AppKit sends the chosen action after tracking ends.
            Task { opened(false) }
        }
    }

    func makeNSView(context _: Context) -> Probe { Probe() }
    func updateNSView(_ probe: Probe, context _: Context) { probe.opened = opened }
}

struct SidebarSelectableRow<Content: View>: View {
    let isSelected: Bool
    let colors: ThemePaletteColors
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(backgroundColor)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onKeyPress(keys: [.return, .space]) { press in
            guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
            action()
            return .handled
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backgroundColor: Color {
        if isSelected {
            return colors.selection.swiftUIColor
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.45)
        }
        return Color.clear
    }
}

struct LibraryActions: View {
    let store: AppStore
    let library: LibraryRecord

    var body: some View {
        if library.isSample {
            Button("Replay tour", systemImage: "play") { store.startFieldNotesTour() }
                .disabled(store.personalLibraries.isEmpty || store.welcomeFlow.isPreparingSample)
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([library.rootURL])
            }
            Divider()
            Button("Hide Field Notes…", systemImage: "eye.slash") { store.libraryPendingRemoval = library }
        } else {
            personalActions
        }
    }

    @ViewBuilder private var personalActions: some View {
        let access = store.libraryAgentAccess(for: library.id)
        let index = store.personalLibraries.firstIndex { $0.id == library.id }
        let offline = store.offlineLibraryIDs.contains(library.id)
        CreationActions(store: store, destination: .library(library.id))
        Divider()
        Section(store.libraryLabel(for: library.id)) {
            Text(access.summary)
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([library.rootURL])
            }.disabled(offline)
            Button("Rename…", systemImage: "pencil") {
                store.renameDraft = library.displayName
                store.renamingLibrary = library
            }
        }
        Divider()
        Button("Exclusions…", systemImage: "folder.badge.minus") { store.openExclusionsEditor(for: library.id) }
        Button("Agent Access…", systemImage: "lock.shield") { store.openSharingSettings(for: library.id) }
        if offline || access.folderBlocked {
            Button("Reconnect Folder…", systemImage: "folder.badge.gearshape") { store.presentReconnectPanel(for: library.id) }
        }
        Button("Refresh", systemImage: "arrow.clockwise") { store.scanLibrary(id: library.id) }
        Divider()
        Button("Move Up", systemImage: "arrow.up") { store.moveLibrary(id: library.id, offset: -1) }.disabled(index == 0)
        Button("Move Down", systemImage: "arrow.down") { store.moveLibrary(id: library.id, offset: 1) }.disabled(index == store.personalLibraries.count - 1)
        Divider()
        Button("Remove from Neon Ink…", systemImage: "trash", role: .destructive) { store.libraryPendingRemoval = library }
    }
}

struct LibraryPrompts: ViewModifier {
    @Bindable var store: AppStore

    func body(content: Content) -> some View {
        let pendingRemovalState = store.libraryPendingRemoval.map {
            SidebarView.removalConfirmationState(for: $0, blocker: store.libraryRemovalBlocker(for: $0.id), label: store.libraryLabel(for: $0.id))
        }
        return content
            .alert(
                "Rename Library",
                isPresented: Binding(
                    get: { store.renamingLibrary != nil },
                    set: { if !$0 { store.renamingLibrary = nil } }
                ),
                presenting: store.renamingLibrary
            ) { library in
                TextField("Library name", text: $store.renameDraft)
                Button("Cancel", role: .cancel) {
                    store.renamingLibrary = nil
                }
                Button("Rename") {
                    store.renameLibrary(id: library.id, to: store.renameDraft)
                    store.renamingLibrary = nil
                }
                .disabled(store.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: { library in
                Text("Choose a display name for “\(store.libraryLabel(for: library.id))”. The folder on disk keeps its name.")
            }
            .alert(
                store.libraryPendingRemoval?.isSample == true ? "Hide Field Notes?" : "Remove Library from Neon Ink?",
                isPresented: Binding(
                    get: { store.libraryPendingRemoval != nil },
                    set: { if !$0 { store.libraryPendingRemoval = nil } }
                ),
                presenting: pendingRemovalState
            ) { confirmation in
                Button("Cancel", role: .cancel) {
                    store.libraryPendingRemoval = nil
                }
                Button(confirmation.library.isSample ? "Hide" : "Remove", role: .destructive) {
                    store.removeLibrary(id: confirmation.library.id)
                    store.libraryPendingRemoval = nil
                }
                .disabled(confirmation.hasActiveEdits)
            } message: { confirmation in
                if confirmation.library.isSample && !confirmation.hasActiveEdits {
                    Text("Your saved edits stay on this Mac. Hiding Field Notes clears its local history, unsaved changes and comments. Add it again from Help → Getting Started.")
                } else {
                    Text(confirmation.message)
                }
            }
    }
}
