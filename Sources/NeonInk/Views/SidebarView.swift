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

    private var totalDocumentCount: Int {
        store.connectedDocumentCount
    }

    var body: some View {
        let colors = store.activeColors
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        allLibrariesRow(colors: colors)
                            .padding(.top, 8)

                        let favoritesSelected = store.middlePane == .documents && store.documentScope == .favorites
                        SidebarSelectableRow(isSelected: favoritesSelected, colors: colors, action: { store.selectSidebar(.favorites) }) {
                            HStack(spacing: 7) {
                                Image(systemName: favoritesSelected ? "star.fill" : "star")
                                    .frame(width: 16)
                                    .foregroundStyle(favoritesSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                                    .accessibilityHidden(true)
                                Text("Favorites").foregroundStyle(colors.text.swiftUIColor)
                                Spacer()
                            }
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .accessibilityLabel("Favorites")
                        .accessibilityHint("Browse starred documents across libraries")

                        searchRow(colors: colors)

                        SidebarSelectableRow(isSelected: false, colors: colors, action: { store.showsTagBrowser = true }) {
                            HStack(spacing: 7) {
                                Image(systemName: "tag").frame(width: 16)
                                    .foregroundStyle(colors.mutedText.swiftUIColor)
                                Text("Browse tags").foregroundStyle(colors.text.swiftUIColor)
                                Spacer()
                            }
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }

                        if store.showsInboxRow {
                            reviewInboxRow(colors: colors)
                        }

                        recentlyChangedRow(colors: colors)

                        if !store.savedSearches.isEmpty {
                            sectionHeader("Collections", colors: colors).padding(.top, 12)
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
                        }.padding(.trailing, 8)
                            .padding(.top, 12)
                            .padding(.bottom, 2)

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

        var isRemoveDisabled: Bool {
            hasActiveEdits
        }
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
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text(update.sidebarTitle)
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

    private func whatsNewRow(colors: ThemePaletteColors) -> some View {
        let version = store.whatsNewVersionDisplayLabel ?? ""
        return HStack(spacing: 6) {
            Button {
                store.openWhatsNew()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .frame(width: 16)
                        .accessibilityHidden(true)

                    Text("What’s New")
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
        HStack(spacing: 8) {
            Button {
                store.requestsAppearanceSettings = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "paintpalette")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.accent.swiftUIColor)
                    Text("Appearance")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose themes in Appearance")
            .accessibilityLabel("Appearance")
            .accessibilityHint("Choose light and dark themes or customize the palette")

            Spacer(minLength: 4)

            Button {
                store.quickOpen()
            } label: {
                Text("⌘K")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(colors.windowBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Quick Open (⌘K)")
            .accessibilityLabel("Quick Open")
            .accessibilityHint("Search and open any document across your libraries")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: - Rows

    private func allLibrariesRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.middlePane == .documents && store.documentScope == .allLibraries

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectSidebar(.allLibraries) }
        ) {
            HStack(spacing: 7) {
                Image(systemName: "books.vertical")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text("All Libraries")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .layoutPriority(1)

                SidebarTrailing { countBadge(totalDocumentCount, isSelected: isSelected, colors: colors) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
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
            HStack(spacing: 7) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text("Search text")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("⌥⌘F")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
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
            HStack(spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        isSelected || status.badge != nil
                            ? colors.accent.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text("Inbox")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badge = status.badge {
                    countBadge(badge, isSelected: true, colors: colors)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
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
            HStack(spacing: 7) {
                Image(systemName: "clock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text("Changes")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .accessibilityLabel("Changes")
        .accessibilityHint("Browse file changes and agent edits, newest first")
    }

    private func sectionHeader(_ title: String, colors: ThemePaletteColors) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .padding(.horizontal, 8)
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
        .padding(.horizontal, 8)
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
        let symbol = cloud ? "icloud" : "folder"
        let isScanning = store.scanningLibraryIDs.contains(library.id)
        let progress = store.indexingProgress(for: library.id)
        let folders = store.folderTreesByLibrary[library.id] ?? []
        let hasFolders = !folders.isEmpty
        let isExpanded = store.expandedLibraryIDs.contains(library.id) || store.editingUnder(library.id, path: "")
        let docCount = store.documentsByLibrary[library.id]?.count ?? 0
        let access = store.libraryAgentAccess(for: library.id)
        // The outline follows the store, which can keep its target when SwiftUI’s focus clears.
        let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: ""), folder: true)
        let showsMenu = hoveredLibrary == library.id || store.focusedLibraryItem == target
            || focus?.id == library.id || openMenu == library.id

        VStack(alignment: .leading, spacing: 2) {
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: {
                    focus = .row(library.id)
                    store.selectFolderRow(DocumentID(libraryID: library.id, relativePath: ""))
                }
            ) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if hasFolders {
                            Button {
                                toggleLibraryExpanded(library.id)
                            } label: {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(colors.mutedText.swiftUIColor)
                                    .frame(width: 14, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isExpanded ? "Collapse \(label)" : "Expand \(label)")
                            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                        } else {
                            Color.clear
                                .frame(width: 14, height: 16)
                        }

                        if isOffline {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.orange)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: isSelected ? symbol + ".fill" : symbol)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(library.displayName)
                                    .font(.system(size: 13))
                                    .foregroundStyle(colors.text.swiftUIColor)
                                    .layoutPriority(1)

                                SidebarTrailing {
                                    if isOffline {
                                        EmptyView()
                                    } else if let progress {
                                        Circle()
                                            .stroke(colors.mutedText.swiftUIColor.opacity(0.25), lineWidth: 2)
                                            .overlay {
                                                Circle()
                                                    .trim(from: 0, to: progress.fraction)
                                                    .stroke(colors.accent.swiftUIColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                                    .rotationEffect(.degrees(-90))
                                            }
                                            .frame(width: 14, height: 14)
                                            .padding(.horizontal, 4)
                                            .help("Updating search · \(progress.countLabel)")
                                            .accessibilityHidden(true)
                                    } else if isScanning {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .accessibilityLabel("Scanning \(label)")
                                    } else if pending {
                                        Text("…").foregroundStyle(colors.mutedText.swiftUIColor).help("Contents not listed yet")
                                    } else {
                                        countBadge(docCount, isSelected: isSelected, colors: colors)
                                    }
                                }
                                .opacity(showsMenu ? 0 : 1)
                            }
                            let context = Self.libraryContext(name: library.displayName, label: label)
                            if context != nil || isOffline {
                                HStack(spacing: 4) {
                                    // The status comes first so a long path can’t push it out.
                                    if isOffline { Text("Offline").foregroundStyle(.orange).fixedSize() }
                                    if isOffline, context != nil { Text("·").accessibilityHidden(true) }
                                    if let context { Text(context) }
                                }
                                .font(.system(size: 11))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                            }
                        }
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }

                    if store.sidebarOffersRecovery(for: library.id) {
                        SidebarWarningButton(title: "Reconnect Folder…", systemImage: "arrow.triangle.2.circlepath") {
                            store.presentReconnectPanel(for: library.id)
                        }
                        .accessibilityLabel("Reconnect \(label)")
                        .accessibilityHint("Choose the folder in its current location")
                    }
                    if let warning = access.warning {
                        SidebarWarningButton(title: warning, systemImage: "exclamationmark.shield") {
                            store.openSharingSettings(for: library.id)
                        }
                        .help("\(access.summary). Click to review agent access.")
                        .accessibilityLabel("\(warning). Review agent access for \(label)")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .accessibilityLabel(
                (isOffline
                    ? "\(label), Offline library"
                    : "\(label), \(pending ? "Contents not listed yet" : Self.documentCountLabel(docCount))")
                    + (cloud ? ", iCloud Drive" : "") + ", " + access.spoken + (progress.map { ", Updating search, \($0.countLabel)" } ?? "")
            )
            .help(cloud ? "iCloud Drive\n\(library.rootPath)" : library.rootPath)
            .accessibilityHint(label == library.displayName ? "Select to browse documents in \(label)" : "Browse \(library.rootPath)")
            .libraryItem(store, id: DocumentID(libraryID: library.id, relativePath: ""), folder: true, focused: focus == .row(library.id))
            .focused($focus, equals: .row(library.id))
            .onChange(of: isSelected) { _, selected in
                // A click on another row can leave focus here without an outline.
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
                CreationActions(store: store, destination: .library(library.id))
                Button("Agent Access…") { store.openSharingSettings(for: library.id) }
            }
            .overlay(alignment: .sidebarTrailing) {
                if showsMenu {
                    SidebarRowMenu(label: "Manage \(label)", colors: colors, opened: { openMenu = $0 ? library.id : nil }) { LibraryActions(store: store, library: library) }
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

    private func countBadge(_ count: Int, isSelected: Bool, colors: ThemePaletteColors) -> some View {
        Text("\(count)")
            .lineLimit(1)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(isSelected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
                Capsule()
                    .fill(
                        isSelected
                            ? colors.accent.swiftUIColor.opacity(0.18)
                            : colors.windowBackground.swiftUIColor.opacity(0.7)
                    )
            )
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
        let leadingIndent = min(CGFloat(depth) * 14, 54)
        let target = LibraryTarget(id: DocumentID(libraryID: node.libraryID, relativePath: node.relativePath), folder: true)
        let destination = SidebarSelection.folder(libraryID: node.libraryID, relativePath: node.relativePath)
        let showsMenu = hovered || store.focusedLibraryItem == target || focus != nil || menuOpen

        VStack(alignment: .leading, spacing: 2) {
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: {
                    focus = .row(node.id)
                    store.selectFolderRow(DocumentID(libraryID: node.libraryID, relativePath: node.relativePath))
                }
            ) {
                HStack(spacing: 5) {
                    Color.clear
                        .frame(width: leadingIndent, height: 1)

                    if hasChildren {
                        Button {
                            if isExpanded {
                                expandedFolderIDs.remove(node.id)
                            } else {
                                expandedFolderIDs.insert(node.id)
                            }
                        } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .frame(width: 14, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isExpanded ? "Collapse folder \(node.name)" : "Expand folder \(node.name)")
                        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                    } else {
                        Color.clear
                            .frame(width: 14, height: 16)
                    }

                    Image(systemName: isSelected ? "folder.fill" : "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                        .frame(width: 14)
                        .accessibilityHidden(true)

                    Text(node.name)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    SidebarTrailing {
                        if pending, !offline {
                            Text("…").help("Contents not listed yet")
                        } else if !offline {
                            Label("\(node.documentCount)", systemImage: "doc.text").fixedSize().help(SidebarView.documentCountLabel(node.documentCount))
                        }
                    }
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .opacity(showsMenu ? 0 : 1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .accessibilityLabel("Folder \(node.name), \(offline ? "Offline" : pending ? "Contents not listed yet" : SidebarView.documentCountLabel(node.documentCount))")
            .libraryItem(store, id: DocumentID(libraryID: node.libraryID, relativePath: node.relativePath), folder: true, focused: focus == .row(node.id))
            .focused($focus, equals: .row(node.id))
            .onChange(of: isSelected) { _, selected in
                // A click on another row can leave focus here without an outline.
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
            .overlay(alignment: .sidebarTrailing) {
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

private enum SidebarTrailingCenter: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
}

extension Alignment {
    /// Centers a row’s menu on its count, even when the row has a warning underneath.
    static let sidebarTrailing = Alignment(horizontal: .trailing, vertical: VerticalAlignment(SidebarTrailingCenter.self))
}

/// Holds a row’s count or status. Give the name layout priority so a count that
/// doesn’t fit disappears before the name shortens. The menu needs `minWidth`, so
/// that space stays reserved and the name keeps its width when the menu appears.
struct SidebarTrailing<Content: View>: View {
    var minWidth = SidebarRowMenuMetrics.width
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { content() }.fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .trailing)
        .alignmentGuide(Alignment.sidebarTrailing.vertical) { $0[VerticalAlignment.center] }
    }
}

enum SidebarRowMenuMetrics {
    static let width: CGFloat = 22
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
        .frame(width: SidebarRowMenuMetrics.width, height: 22)
        .padding(.trailing, 6)
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in opened(true) }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            // AppKit sends the chosen action after tracking ends.
            Task { opened(false) }
        }
        .onDisappear { opened(false) }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Sits under the name so a warning never competes with it for space.
private struct SidebarWarningButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.orange.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(Color.orange.opacity(0.4), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.leading, 26)
    }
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
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            isSelected ? colors.accent.swiftUIColor.opacity(0.35) : Color.clear,
                            lineWidth: 1
                        )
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
        let access = store.libraryAgentAccess(for: library.id)
        let index = store.libraries.firstIndex { $0.id == library.id }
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
        if offline || access.warning != nil {
            Button("Reconnect Folder…", systemImage: "folder.badge.gearshape") { store.presentReconnectPanel(for: library.id) }
        }
        Button("Refresh", systemImage: "arrow.clockwise") { store.scanLibrary(id: library.id) }
        Divider()
        Button("Move Up", systemImage: "arrow.up") { store.moveLibrary(id: library.id, offset: -1) }.disabled(index == 0)
        Button("Move Down", systemImage: "arrow.down") { store.moveLibrary(id: library.id, offset: 1) }.disabled(index == store.libraries.count - 1)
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
                "Remove Library from Neon Ink?",
                isPresented: Binding(
                    get: { store.libraryPendingRemoval != nil },
                    set: { if !$0 { store.libraryPendingRemoval = nil } }
                ),
                presenting: pendingRemovalState
            ) { confirmation in
                Button("Cancel", role: .cancel) {
                    store.libraryPendingRemoval = nil
                }
                Button("Remove", role: .destructive) {
                    store.removeLibrary(id: confirmation.library.id)
                    store.libraryPendingRemoval = nil
                }
                .disabled(confirmation.isRemoveDisabled)
            } message: { confirmation in
                Text(confirmation.message)
            }
    }
}
