import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct SidebarView: View {
    @Bindable var store: AppStore

    @State private var hoveredLibrary: UUID?
    @FocusState private var focusedLibrary: UUID?

    static func documentCountLabel(_ count: Int) -> String {
        count == 1 ? "1 document" : "\(count) documents"
    }

    private var totalDocumentCount: Int {
        store.libraries.reduce(0) { partial, lib in
            partial + (store.documentsByLibrary[lib.id]?.count ?? 0)
        }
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
                            .font(.system(size: 13, weight: favoritesSelected ? .semibold : .medium))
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

                Spacer(minLength: 4)

                if !version.isEmpty {
                    Text(version)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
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

                    Spacer(minLength: 4)

                    if !version.isEmpty {
                        Text(version)
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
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
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                countBadge(totalDocumentCount, isSelected: isSelected, colors: colors)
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
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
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
        let counts = store.inbox.sidebarCounts
        let pendingCount = counts.needsReview
        let offline = store.offlineLibraries()
        let allOffline = offline != nil && offline?.items.count == store.libraries.count

        return SidebarSelectableRow(
            isSelected: isSelected,
            colors: colors,
            action: { store.selectReviewInbox() }
        ) {
            HStack(spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        isSelected || pendingCount > 0
                            ? colors.accent.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text("Inbox")
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                // With every library offline, a zero would look like an all-clear.
                if !allOffline {
                    countBadge(pendingCount, isSelected: isSelected || pendingCount > 0, colors: colors)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .accessibilityLabel(
            allOffline ? "Inbox, libraries offline"
                : "Inbox, \(pendingCount) to review, \(counts.unreadNeedsReview) unread, \(counts.readNeedsReview) already opened"
                + (offline.map { ", \($0.title)" } ?? "")
        )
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
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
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
        let grantStatus = store.mcpGrantStatus(for: library.id)
        let sharingAccessibilitySuffix: String = {
            switch grantStatus {
            case .off:
                return ""
            case .active(let level):
                return ", shared with agents (\(level.displayName))"
            case .inactiveRootUnavailable, .invalidatedRootMismatch:
                return ", agent access paused"
            }
        }()

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 2) {
                SidebarSelectableRow(
                    isSelected: isSelected,
                    colors: colors,
                    action: {
                        focusedLibrary = library.id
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
                                Text(library.displayName)
                                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(colors.text.swiftUIColor)
                                if let context = Self.libraryContext(name: library.displayName, label: label) {
                                    Text(context)
                                        .font(.system(size: 11))
                                        .foregroundStyle(colors.mutedText.swiftUIColor)
                                }
                            }
                            .lineLimit(1)
                            .truncationMode(.tail)

                            Spacer(minLength: 4)

                            if grantStatus != .off && !isOffline {
                                sharingIndicatorBadge(for: library, status: grantStatus, colors: colors)
                            }

                            if isOffline {
                                Text("Offline")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule()
                                            .fill(Color.orange.opacity(0.14))
                                    )
                                    .overlay(
                                        Capsule()
                                            .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                                    )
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
                            } else {
                                if pending {
                                    Text("…").foregroundStyle(colors.mutedText.swiftUIColor).help("Contents not listed yet")
                                } else {
                                    countBadge(docCount, isSelected: isSelected, colors: colors)
                                }
                            }
                        }

                        if isOffline, !store.listOffersRecovery(for: library.id) {
                            HStack(spacing: 6) {
                                Spacer().frame(width: 20)
                                Button {
                                    store.presentReconnectPanel(for: library.id)
                                } label: {
                                    Label("Reconnect Folder…", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(Color.orange.opacity(0.12))
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Reconnect \(label)")
                                .accessibilityHint("Choose the folder in its current location")
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
                .accessibilityLabel(
                    (isOffline
                        ? "\(label), Offline library"
                        : "\(label), \(pending ? "Contents not listed yet" : Self.documentCountLabel(docCount))")
                        + (cloud ? ", iCloud Drive" : "") + sharingAccessibilitySuffix + (progress.map { ", Updating search, \($0.countLabel)" } ?? "")
                )
                .help(cloud ? "iCloud Drive\n\(library.rootPath)" : library.rootPath)
                .accessibilityHint(label == library.displayName ? "Select to browse documents in \(label)" : "Browse \(library.rootPath)")
                .libraryItem(store, id: DocumentID(libraryID: library.id, relativePath: ""), folder: true, focused: focusedLibrary == library.id)
                .focused($focusedLibrary, equals: library.id)
                .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
                    guard let request, request.root, request.id.libraryID == library.id else { return }
                    focusedLibrary = library.id
                    store.setItemFocus(request, active: true)
                    store.itemFeedback.focusRequest = nil
                }
                .id(DocumentID(libraryID: library.id, relativePath: ""))
                if isSelected || hoveredLibrary == library.id || focusedLibrary == library.id {
                    if !isOffline {
                        FolderPlus(store: store, destination: .library(library.id), parent: label)
                    }
                    Menu { LibraryActions(store: store, library: library) } label: {
                        Image(systemName: "ellipsis.circle")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Manage \(label)").accessibilityLabel("Manage \(label)")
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

    private func sharingIndicatorBadge(
        for library: LibraryRecord,
        status: MCPGrantStatus,
        colors: ThemePaletteColors
    ) -> some View {
        let iconName: String
        let badgeText: String
        let helpText: String
        let isWarning: Bool
        let isReadWrite: Bool

        switch status {
        case .active(.readOnly):
            iconName = "eye"
            badgeText = "RO"
            helpText = "Shared with agents (Read Only) — click to configure"
            isWarning = false
            isReadWrite = false
        case .active(.readWrite):
            iconName = "pencil"
            badgeText = "RW"
            helpText = "Shared with agents (Read & Write) — click to configure"
            isWarning = false
            isReadWrite = true
        case .inactiveRootUnavailable, .invalidatedRootMismatch:
            iconName = "exclamationmark.shield"
            badgeText = "Paused"
            helpText = "Agent access paused because the folder changed or is unavailable — click to configure"
            isWarning = true
            isReadWrite = false
        case .off, .active(.off):
            iconName = "lock"
            badgeText = "Off"
            helpText = "Agent access is off"
            isWarning = false
            isReadWrite = false
        }

        let foreground: Color = isWarning
            ? .orange
            : (isReadWrite ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
        let background: Color = isWarning
            ? Color.orange.opacity(0.14)
            : (isReadWrite ? colors.accent.swiftUIColor.opacity(0.14) : colors.windowBackground.swiftUIColor.opacity(0.7))
        let stroke: Color = isWarning
            ? Color.orange.opacity(0.45)
            : (isReadWrite ? colors.accent.swiftUIColor.opacity(0.35) : colors.border.swiftUIColor)

        return Button {
            store.openSharingSettings(for: library.id)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: iconName)
                    .font(.system(size: 8.5, weight: .semibold))
                Text(badgeText)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(background))
            .overlay(Capsule().stroke(stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("Configure agent access for \(store.libraryLabel(for: library.id))")
    }

    private func countBadge(_ count: Int, isSelected: Bool, colors: ThemePaletteColors) -> some View {
        Text("\(count)")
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
    @FocusState private var focused: Bool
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
        let hasChildren = !node.children.isEmpty
        let isExpanded = expandedFolderIDs.contains(node.id) || store.editingUnder(node.libraryID, path: node.relativePath)
        let leadingIndent = min(CGFloat(depth) * 14, 54)

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 2) {
                SidebarSelectableRow(
                    isSelected: isSelected,
                    colors: colors,
                    action: {
                        focused = true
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
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Group {
                            if pending {
                                Text("…").help("Contents not listed yet")
                            } else {
                                Label("\(node.documentCount)", systemImage: "doc.text").fixedSize().help(SidebarView.documentCountLabel(node.documentCount))
                            }
                        }
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
                .accessibilityLabel("Folder \(node.name), \(pending ? "Contents not listed yet" : SidebarView.documentCountLabel(node.documentCount))")
                .libraryItem(store, id: DocumentID(libraryID: node.libraryID, relativePath: node.relativePath), folder: true, focused: focused)
                .focused($focused)
                .onChange(of: store.itemFeedback.focusRequest, initial: true) { _, request in
                    guard let request, request.folder, request.id.libraryID == node.libraryID,
                          request.id.relativePath == node.relativePath else { return }
                    focused = true
                    store.setItemFocus(request, active: true)
                    store.itemFeedback.focusRequest = nil
                }
                .id(DocumentID(libraryID: node.libraryID, relativePath: node.relativePath))
                .accessibilityHint("Filter document list to \(node.relativePath)")

                if hovered || focused || isSelected {
                    FolderPlus(store: store, destination: .folder(libraryID: node.libraryID, relativePath: node.relativePath), parent: node.name)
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
        let status = store.mcpGrantStatus(for: library.id)
        let index = store.libraries.firstIndex { $0.id == library.id }
        let offline = store.offlineLibraryIDs.contains(library.id)
        CreationActions(store: store, destination: .library(library.id))
        Divider()
        Section(store.libraryLabel(for: library.id)) {
            Text(status.isBlocked ? "Agent access paused" : (status.effectiveLevel == .off ? "Agent access off in Neon Ink" : "Agents · \(status.effectiveLevel.displayName)"))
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
        if offline || status.isBlocked {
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
