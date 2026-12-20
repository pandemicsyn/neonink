import NeonInkCore
import SwiftUI

/// Pure selection and diagnostic logic for `LibrarySharingSettingsView`.
public enum LibrarySharingViewLogic {
    public static func syncedSelectedLevel(
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?
    ) -> MCPAccessLevel {
        if isOffline || storeErrorMessage != nil {
            return .off
        }
        return grantStatus.effectiveLevel
    }

    public static func folderUnavailable(
        grantStatus: MCPGrantStatus,
        isOffline: Bool
    ) -> Bool {
        if isOffline {
            return true
        }
        if case .inactiveRootUnavailable = grantStatus {
            return true
        }
        return false
    }

    public static func canSave(
        selectedLevel: MCPAccessLevel,
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?
    ) -> Bool {
        guard storeErrorMessage == nil else {
            return false
        }
        if folderUnavailable(grantStatus: grantStatus, isOffline: isOffline) && selectedLevel != .off {
            return false
        }
        if grantStatus.isBlocked {
            return true
        }
        return selectedLevel != grantStatus.effectiveLevel
    }

    public static func canResetGrants(
        storeError: MCPAccessError?,
        storeErrorMessage: String?
    ) -> Bool {
        if let storeError {
            return storeError == .invalidGrantState
        }
        return storeErrorMessage != nil
    }
}

/// Themed per-library MCP agent sharing settings sheet.
///
/// Allows explicit selection of Off, Read Only, or Read & Write access for a single registered
/// library while clearly showing exclusions, safeguards, and fail-closed diagnostics.
public struct LibrarySharingSettingsView: View {
    private let library: LibraryRecord
    private let grantStatus: MCPGrantStatus
    private let isOffline: Bool
    private let storeError: MCPAccessError?
    private let storeErrorMessage: String?
    private let colors: ThemePaletteColors
    private let onSave: (UUID, MCPAccessLevel) -> Void
    private let onOpenExclusions: (UUID) -> Void
    private let onResetAllGrants: () -> Void
    private let onCancel: () -> Void

    @State private var selectedLevel: MCPAccessLevel

    public init(
        library: LibraryRecord,
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeError: MCPAccessError? = nil,
        storeErrorMessage: String?,
        colors: ThemePaletteColors,
        onSave: @escaping (UUID, MCPAccessLevel) -> Void,
        onOpenExclusions: @escaping (UUID) -> Void,
        onResetAllGrants: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.library = library
        self.grantStatus = grantStatus
        self.isOffline = isOffline
        self.storeError = storeError
        self.storeErrorMessage = storeErrorMessage
        self.colors = colors
        self.onSave = onSave
        self.onOpenExclusions = onOpenExclusions
        self.onResetAllGrants = onResetAllGrants
        self.onCancel = onCancel
        _selectedLevel = State(
            initialValue: LibrarySharingViewLogic.syncedSelectedLevel(
                grantStatus: grantStatus,
                isOffline: isOffline,
                storeErrorMessage: storeErrorMessage
            )
        )
    }

    private var folderUnavailable: Bool {
        LibrarySharingViewLogic.folderUnavailable(grantStatus: grantStatus, isOffline: isOffline)
    }

    private var canResetGrants: Bool {
        LibrarySharingViewLogic.canResetGrants(storeError: storeError, storeErrorMessage: storeErrorMessage)
    }

    private var canSave: Bool {
        LibrarySharingViewLogic.canSave(
            selectedLevel: selectedLevel,
            grantStatus: grantStatus,
            isOffline: isOffline,
            storeErrorMessage: storeErrorMessage
        )
    }

    private func syncSelectedLevel() {
        selectedLevel = LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: grantStatus,
            isOffline: isOffline,
            storeErrorMessage: storeErrorMessage
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            header

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let storeErrorMessage {
                        storeErrorBanner(message: storeErrorMessage)
                    } else if grantStatus.isBlocked || folderUnavailable {
                        blockedStatusBanner
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(MCPAccessLevel.allCases, id: \.self) { level in
                            accessLevelCard(level)
                        }
                    }

                    safeguardsCard
                }
                .padding(16)
            }
            .background(colors.listBackground.swiftUIColor)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 520)
        .background(colors.windowBackground.swiftUIColor)
        .onChange(of: library.id) { _, _ in
            syncSelectedLevel()
        }
        .onChange(of: grantStatus) { _, _ in
            syncSelectedLevel()
        }
        .onChange(of: isOffline) { _, newOffline in
            if newOffline {
                syncSelectedLevel()
            }
        }
        .onChange(of: storeErrorMessage) { _, _ in
            syncSelectedLevel()
        }
        .onChange(of: storeError) { _, _ in
            syncSelectedLevel()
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
                Image(systemName: "lock.shield")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Agent Access for “\(library.displayName)”")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 8)

                statusBadge
            }

            Text(library.rootPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.head)

            Text("Control whether local MCP agents can read or revise Markdown and HTML files and access explicitly shared comments in this library.")
                .font(.system(size: 11.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var statusBadge: some View {
        let label: String
        let isWarning: Bool
        let isActive: Bool

        if storeErrorMessage != nil || grantStatus.isBlocked {
            label = "Blocked"
            isWarning = true
            isActive = false
        } else {
            label = grantStatus.effectiveLevel.displayName
            isWarning = false
            isActive = grantStatus.effectiveLevel != .off
        }

        let foreground: Color = isWarning
            ? .orange
            : (isActive ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
        let background: Color = isWarning
            ? Color.orange.opacity(0.14)
            : (isActive ? colors.accent.swiftUIColor.opacity(0.14) : colors.sidebarBackground.swiftUIColor)
        let stroke: Color = isWarning
            ? Color.orange.opacity(0.45)
            : (isActive ? colors.accent.swiftUIColor.opacity(0.35) : colors.border.swiftUIColor)

        return Text(label)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(background))
            .overlay(Capsule().stroke(stroke, lineWidth: 1))
    }

    // MARK: - Warning Banners

    private func storeErrorBanner(message: String) -> some View {
        let title: String = canResetGrants
            ? "Sharing configuration needs reset"
            : "Library state is unavailable or invalid"
        let detail: String = canResetGrants
            ? "\(message) All libraries are currently private to MCP agents."
            : "\(message) All libraries remain private to MCP agents until library state is valid."

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)

                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if canResetGrants {
                HStack {
                    Spacer()
                    Button {
                        onResetAllGrants()
                    } label: {
                        M2SecondaryButtonLabel(
                            "Reset Sharing Settings",
                            systemImage: "arrow.counterclockwise",
                            colors: colors,
                            tint: .orange
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset Sharing Settings")
                    .accessibilityHint("Clears the invalid agent sharing file so all libraries start private")
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
    }

    private var blockedStatusBanner: some View {
        let title: String
        let detail: String

        switch grantStatus {
        case .invalidatedRootMismatch(let configured):
            title = "Agent access paused because the folder changed"
            detail = "Previously set to \(configured.displayName), but the directory identity or path changed on disk. Neon Ink blocked agent access automatically. Turn sharing Off or save a new choice to verify the current folder."
        case .inactiveRootUnavailable(let configured):
            title = "Agent access paused while folder is unavailable"
            detail = "Previously set to \(configured.displayName). MCP agents cannot access this library while it is offline. Reconnecting the folder will also turn agent access off."
        case .off, .active:
            title = "Folder is currently unavailable"
            detail = "Reconnect or restore this folder before enabling agent access."
        }

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.orange.opacity(0.4), lineWidth: 1)
        )
    }

    // MARK: - Option Cards

    private func accessLevelCard(_ level: MCPAccessLevel) -> some View {
        let isSelected = (selectedLevel == level)
        let isDisabled = (storeErrorMessage != nil) || (folderUnavailable && level != .off)

        return Button {
            selectedLevel = level
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: iconName(for: level))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                            .accessibilityHidden(true)

                        Text(level.displayName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(colors.text.swiftUIColor)

                        if level == .off {
                            Text("Default")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(colors.sidebarBackground.swiftUIColor)
                                )
                                .overlay(
                                    Capsule()
                                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                                )
                        }

                        Spacer(minLength: 4)
                    }

                    Text(level.summaryDescription)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? colors.selection.swiftUIColor
                            : colors.windowBackground.swiftUIColor.opacity(0.85)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSelected ? colors.accent.swiftUIColor.opacity(0.55) : colors.border.swiftUIColor,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
        .accessibilityLabel("\(level.displayName): \(level.summaryDescription)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func iconName(for level: MCPAccessLevel) -> String {
        switch level {
        case .off: return "lock.fill"
        case .readOnly: return "eye"
        case .readWrite: return "pencil.and.outline"
        }
    }

    // MARK: - Safeguards

    private var safeguardsCard: some View {
        let exclusionCount = library.exclusions.count

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.minus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text(
                    exclusionCount == 1
                        ? "1 exclusion rule is enforced automatically for MCP agents."
                        : "\(exclusionCount) exclusion rules are enforced automatically for MCP agents."
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)

                Spacer(minLength: 8)

                Button {
                    onOpenExclusions(library.id)
                } label: {
                    M2SecondaryButtonLabel("Manage Exclusions…", colors: colors)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Manage Exclusions for \(library.displayName)")
            }

            Text("Neon Ink shares only non-excluded Markdown and HTML files in this folder and explicitly shared comments. Private notes, highlights, drafts, reading positions, and approvals remain local. Only people can approve revisions or resolve threads. Removing or reconnecting this library turns agent access off. Agents with their own file access can still read or edit files independently.")
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colors.sidebarBackground.swiftUIColor.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Text("Rechecked on every MCP request")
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
                onSave(library.id, selectedLevel)
            } label: {
                M2PrimaryButtonLabel("Save Access", systemImage: "checkmark", colors: colors)
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .opacity(canSave ? 1.0 : 0.5)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Save Agent Access")
            .accessibilityHint("Save agent access level \(selectedLevel.displayName) for \(library.displayName)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(colors.sidebarBackground.swiftUIColor)
    }
}
