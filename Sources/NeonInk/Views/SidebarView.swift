import AppKit
import NeonInkCore
import SwiftUI

struct SidebarView: View {
    @Bindable var store: AppStore

    @State private var expandedLibraryIDs: Set<UUID> = []
    @State private var expandedFolderIDs: Set<String> = []
    @State private var renamingLibrary: LibraryRecord?
    @State private var renameDraft: String = ""
    @State private var libraryPendingRemoval: LibraryRecord?

    private var totalDocumentCount: Int {
        store.libraries.reduce(0) { partial, lib in
            partial + (store.documentsByLibrary[lib.id]?.count ?? 0)
        }
    }

    var body: some View {
        let colors = store.activeColors
        let pendingRemovalState = libraryPendingRemoval.map { library in
            Self.removalConfirmationState(
                for: library,
                blocker: store.libraryRemovalBlocker(for: library.id)
            )
        }

        VStack(spacing: 0) {
            header(colors: colors)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    allLibrariesRow(colors: colors)
                        .padding(.top, 8)

                    searchRow(colors: colors)

                    reviewInboxRow(colors: colors)

                    recentlyChangedRow(colors: colors)

                    sectionHeader("LIBRARIES", colors: colors)
                        .padding(.top, 12)
                        .padding(.bottom, 2)

                    if store.libraries.isEmpty {
                        emptyLibrariesHint(colors: colors)
                    } else {
                        ForEach(Array(store.libraries.enumerated()), id: \.element.id) { index, library in
                            libraryRowBlock(
                                library: library,
                                index: index,
                                totalCount: store.libraries.count,
                                colors: colors
                            )
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer(colors: colors)
        }
        .background(colors.sidebarBackground.swiftUIColor)
        .alert(
            "Rename Library",
            isPresented: Binding(
                get: { renamingLibrary != nil },
                set: { if !$0 { renamingLibrary = nil } }
            ),
            presenting: renamingLibrary
        ) { library in
            TextField("Library name", text: $renameDraft)
            Button("Cancel", role: .cancel) {
                renamingLibrary = nil
            }
            Button("Rename") {
                store.renameLibrary(id: library.id, to: renameDraft)
                renamingLibrary = nil
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { library in
            Text("Choose a display name for “\(library.displayName)”. This does not rename the folder on disk.")
        }
        .alert(
            "Remove Library from Neon Ink?",
            isPresented: Binding(
                get: { libraryPendingRemoval != nil },
                set: { if !$0 { libraryPendingRemoval = nil } }
            ),
            presenting: pendingRemovalState
        ) { confirmation in
            Button("Cancel", role: .cancel) {
                libraryPendingRemoval = nil
            }
            Button("Remove", role: .destructive) {
                store.removeLibrary(id: confirmation.library.id)
                libraryPendingRemoval = nil
            }
            .disabled(confirmation.isRemoveDisabled)
        } message: { confirmation in
            Text(confirmation.message)
        }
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
        blocker: AppEditorController.LibraryRemovalBlocker?
    ) -> RemovalConfirmationState {
        let hasActiveEdits = (blocker != nil)
        return RemovalConfirmationState(
            library: library,
            hasActiveEdits: hasActiveEdits,
            message: removalConfirmationMessage(
                for: library.displayName,
                hasActiveEdits: hasActiveEdits
            )
        )
    }

    static func removalConfirmationMessage(
        for libraryName: String,
        hasActiveEdits: Bool = false
    ) -> String {
        let base = "Removing “\(libraryName)” permanently deletes Neon Ink’s local data for this library, including stored drafts, private notes, shared comments, and revision approvals. Your source files and folders on disk will not be deleted or modified."
        guard hasActiveEdits else { return base }
        return "\(base) This library currently has active, saving, or pending editor changes — finish or close them before removing it."
    }

    // MARK: - Header & Footer

    private func header(colors: ThemePaletteColors) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "book.pages.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Neon Ink")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                store.presentAddLibraryPanel()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Add Library")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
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
            .help("Add Library Folder (⇧⌘O)")
            .accessibilityLabel("Add Library")
            .accessibilityHint("Choose a local folder to add as a read-only library")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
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
            .help("Open Appearance & Themes (⌘,)")
            .accessibilityLabel("Appearance and Themes")
            .accessibilityHint("Customize reading themes, palette, and typography")

            Spacer(minLength: 4)

            Button {
                store.isQuickOpenPresented = true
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
        let isSelected = store.middlePane == .documents && store.selectedSidebar == .allLibraries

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
        .accessibilityLabel("All Libraries, \(totalDocumentCount) documents")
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

                Text("Search")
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
        .accessibilityLabel("Search Content")
        .accessibilityHint("Full-text search across titles, headings, and document prose (⌥⌘F)")
    }

    private func reviewInboxRow(colors: ThemePaletteColors) -> some View {
        let isSelected = store.isReviewInboxSelected
        let counts = store.reviewInboxCounts
        let pendingCount = counts.needsReview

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

                countBadge(pendingCount, isSelected: isSelected || pendingCount > 0, colors: colors)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .accessibilityLabel(
            "Inbox, \(pendingCount) pending review, \(counts.unreadNeedsReview) unread, \(counts.readNeedsReview) read pending"
        )
        .accessibilityHint("Open Inbox for agent submissions awaiting review")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

                Text("Recently Changed")
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .accessibilityLabel("Recently Changed")
        .accessibilityHint("Browse Markdown and HTML documents sorted by modification date")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
            Text("Add any local folder to read Markdown and HTML reports without modifying files.")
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
        index: Int,
        totalCount: Int,
        colors: ThemePaletteColors
    ) -> some View {
        let isSelected = store.middlePane == .documents && store.selectedSidebar == .library(library.id)
        let isOffline = store.offlineLibraryIDs.contains(library.id)
        let isScanning = store.scanningLibraryIDs.contains(library.id)
        let folders = store.folderTreesByLibrary[library.id] ?? []
        let hasFolders = !folders.isEmpty
        let isExpanded = expandedLibraryIDs.contains(library.id)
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
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: { store.selectSidebar(.library(library.id)) }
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
                            .accessibilityLabel(isExpanded ? "Collapse \(library.displayName)" : "Expand \(library.displayName)")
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
                            Image(systemName: isSelected ? "folder.fill" : "folder")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                        }

                        Text(library.displayName)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(colors.text.swiftUIColor)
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
                        } else if isScanning {
                            ProgressView()
                                .controlSize(.mini)
                                .accessibilityLabel("Scanning \(library.displayName)")
                        } else {
                            countBadge(docCount, isSelected: isSelected, colors: colors)
                        }
                    }

                    if isOffline {
                        HStack(spacing: 6) {
                            Spacer().frame(width: 20)
                            Button {
                                store.presentReconnectPanel(for: library.id)
                            } label: {
                                Label("Reconnect", systemImage: "arrow.triangle.2.circlepath")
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
                            .accessibilityLabel("Reconnect \(library.displayName)")
                            .accessibilityHint("Select the moved or reconnected folder on disk")
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .accessibilityLabel(
                (isOffline
                    ? "\(library.displayName), Offline library"
                    : "\(library.displayName), \(docCount) documents")
                    + sharingAccessibilitySuffix
            )
            .accessibilityHint("Select to browse documents in \(library.displayName)")
            .contextMenu {
                Button {
                    renameDraft = library.displayName
                    renamingLibrary = library
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }

                Button {
                    store.moveLibrary(id: library.id, offset: -1)
                } label: {
                    Label("Move Up", systemImage: "arrow.up")
                }
                .disabled(index == 0)

                Button {
                    store.moveLibrary(id: library.id, offset: 1)
                } label: {
                    Label("Move Down", systemImage: "arrow.down")
                }
                .disabled(index >= totalCount - 1)

                Divider()

                Button {
                    store.openExclusionsEditor(for: library.id)
                } label: {
                    Label("Exclusions…", systemImage: "folder.badge.minus")
                }

                Menu {
                    ForEach(MCPAccessLevel.allCases, id: \.self) { level in
                        Button {
                            store.setMCPAccessLevel(level, for: library.id)
                        } label: {
                            if grantStatus.effectiveLevel == level && !grantStatus.isBlocked && store.mcpAccessStoreErrorMessage == nil {
                                Label(level.displayName, systemImage: "checkmark")
                            } else {
                                Text(level.displayName)
                            }
                        }
                        .disabled(store.mcpAccessStoreErrorMessage != nil || (isOffline && level != .off))
                    }

                    Divider()

                    if store.canResetMCPAccessGrants {
                        Button {
                            _ = store.resetAllMCPAccessGrants()
                        } label: {
                            Label("Reset Sharing Settings", systemImage: "arrow.counterclockwise")
                        }
                    }

                    Button {
                        store.openSharingSettings(for: library.id)
                    } label: {
                        Label("Agent Access Settings…", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Label("Agent Access", systemImage: "lock.shield")
                }

                Button {
                    store.presentReconnectPanel(for: library.id)
                } label: {
                    Label("Reconnect Folder…", systemImage: "folder.badge.gearshape")
                }

                Button {
                    store.scanLibrary(id: library.id)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([library.rootURL])
                } label: {
                    Label("Reveal in Finder", systemImage: "finder")
                }

                Divider()

                Button(role: .destructive) {
                    libraryPendingRemoval = library
                } label: {
                    Label("Remove from Neon Ink…", systemImage: "trash")
                }
            }

            if hasFolders && isExpanded {
                ForEach(folders) { folder in
                    FolderTreeNodeView(
                        node: folder,
                        depth: 1,
                        store: store,
                        expandedFolderIDs: $expandedFolderIDs,
                        colors: colors
                    )
                }
            }
        }
    }

    private func toggleLibraryExpanded(_ id: UUID) {
        if expandedLibraryIDs.contains(id) {
            expandedLibraryIDs.remove(id)
        } else {
            expandedLibraryIDs.insert(id)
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
        .accessibilityLabel("Configure agent access for \(library.displayName)")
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
    let node: FolderNode
    let depth: Int
    let store: AppStore
    @Binding var expandedFolderIDs: Set<String>
    let colors: ThemePaletteColors

    var body: some View {
        let isSelected = store.middlePane == .documents && store.selectedSidebar == .folder(libraryID: node.libraryID, relativePath: node.relativePath)
        let hasChildren = !node.children.isEmpty
        let isExpanded = expandedFolderIDs.contains(node.id)
        let leadingIndent = CGFloat(depth) * 14

        VStack(alignment: .leading, spacing: 2) {
            SidebarSelectableRow(
                isSelected: isSelected,
                colors: colors,
                action: {
                    store.selectSidebar(.folder(libraryID: node.libraryID, relativePath: node.relativePath))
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

                    Text("\(node.documentCount)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .accessibilityLabel("Folder \(node.name), \(node.documentCount) documents")
            .accessibilityHint("Filter document list to \(node.relativePath)")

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

private struct SidebarSelectableRow<Content: View>: View {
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
