import AppKit
import Foundation
import NeonInkCore
import SwiftUI

// MARK: - Conflict Display Mode

/// Presentation layout for `EditorConflictView`.
public enum EditorConflictDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case sideBySideMerge
    case sideBySideDiff

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sideBySideMerge:
            return "Side-by-Side Merge"
        case .sideBySideDiff:
            return "Side-by-Side Diff"
        }
    }

    var compactTitle: String {
        switch self {
        case .sideBySideMerge:
            return "Merge"
        case .sideBySideDiff:
            return "Diff"
        }
    }
}

// MARK: - Adaptive Conflict Layout

enum EditorConflictLayoutTier: Equatable, Sendable {
    /// Ultra-compact split width (< 420pt, e.g. 360pt).
    case narrow
    /// Compact split width (420pt..<640pt, e.g. 460pt).
    case compact
    /// Medium split width (640pt..<840pt, e.g. 690pt).
    case medium
    /// Wide layout (>= 840pt, e.g. 960pt+).
    case regular
}

struct EditorConflictLayout: Equatable, Sendable {
    static let narrowThreshold: CGFloat = 420
    static let compactThreshold: CGFloat = 640
    static let regularThreshold: CGFloat = 840

    let tier: EditorConflictLayoutTier
    let containerWidth: CGFloat

    init(containerWidth: CGFloat) {
        self.containerWidth = containerWidth
        if containerWidth <= 0 || containerWidth >= Self.regularThreshold {
            self.tier = .regular
        } else if containerWidth >= Self.compactThreshold {
            self.tier = .medium
        } else if containerWidth >= Self.narrowThreshold {
            self.tier = .compact
        } else {
            self.tier = .narrow
        }
    }

    // MARK: - Header

    var usesTwoRowHeader: Bool {
        tier == .narrow || tier == .compact
    }

    var usesCompactModePickerLabels: Bool {
        tier != .regular
    }

    var headerHorizontalPadding: CGFloat {
        switch tier {
        case .narrow: return 10
        case .compact: return 12
        case .medium, .regular: return 14
        }
    }

    var headerVerticalPadding: CGFloat {
        usesTwoRowHeader ? 8 : 10
    }

    // MARK: - Pane Headers

    var paneHeaderHorizontalPadding: CGFloat {
        switch tier {
        case .narrow: return 8
        case .compact, .medium: return 10
        case .regular: return 12
        }
    }

    var paneHeaderVerticalPadding: CGFloat {
        usesTwoRowHeader ? 6 : 7
    }

    var paneHeaderMinHeight: CGFloat {
        usesTwoRowHeader ? 32 : 34
    }

    var showsPaneRoleBadges: Bool {
        tier == .medium || tier == .regular
    }

    var showsPaneLineMetrics: Bool {
        tier != .narrow
    }

    var usesCompactCursorMetric: Bool {
        tier == .compact
    }

    var usesIconOnlyPaneCopyButtons: Bool {
        tier == .narrow || tier == .compact
    }

    var draftCopyButtonTitle: String {
        switch tier {
        case .narrow, .compact: return ""
        case .medium: return "Copy"
        case .regular: return "Copy Draft"
        }
    }

    var diskCopyButtonTitle: String {
        switch tier {
        case .narrow, .compact: return ""
        case .medium: return "Copy"
        case .regular: return "Copy On Disk"
        }
    }

    // MARK: - Changed Sections Strip

    var showsHunkStripGuidance: Bool {
        tier == .medium || tier == .regular
    }

    var hunkStripGuidanceText: String {
        switch tier {
        case .medium:
            return "Copy or merge disk changes into your draft."
        default:
            return "Copy or merge individual disk changes into your draft, or edit directly on the left."
        }
    }

    var usesTwoRowHunkChip: Bool {
        tier == .narrow || tier == .compact
    }

    var usesIconOnlyHunkCopyButton: Bool {
        tier == .narrow
    }

    var hunkMergeButtonTitle: String {
        tier == .narrow ? "Merge" : "Merge into Draft"
    }

    var hunkStripHorizontalPadding: CGFloat {
        tier == .narrow ? 10 : 12
    }

    func compactHunkChipWidth(hunkCount: Int) -> CGFloat? {
        guard usesTwoRowHunkChip, containerWidth > 0 else { return nil }
        let horizontalInset = hunkStripHorizontalPadding * 2
        if hunkCount <= 1 {
            return max(220, containerWidth - horizontalInset)
        }
        let maxMultiWidth: CGFloat = tier == .narrow ? 300 : 340
        return min(maxMultiWidth, max(220, containerWidth - horizontalInset - 18))
    }

    // MARK: - Diff Workspace

    var diffWorkspacePadding: CGFloat {
        switch tier {
        case .narrow: return 10
        case .compact: return 12
        case .medium: return 14
        case .regular: return 16
        }
    }

    var usesTwoRowDiffCardHeader: Bool {
        tier == .narrow || tier == .compact
    }

    var diffCardCopyButtonTitle: String {
        switch tier {
        case .narrow: return ""
        case .compact, .medium: return "Copy"
        case .regular: return "Copy On Disk"
        }
    }

    var diffCardMergeButtonTitle: String {
        tier == .narrow ? "Merge" : "Merge into Draft"
    }

    var diffLineNumberWidth: CGFloat {
        switch tier {
        case .narrow: return 24
        case .compact: return 28
        case .medium: return 32
        case .regular: return 34
        }
    }

    var diffLineNumberHorizontalPadding: CGFloat {
        switch tier {
        case .narrow: return 3
        case .compact: return 4
        case .medium: return 5
        case .regular: return 6
        }
    }

    var diffColumnHeaderHorizontalPadding: CGFloat {
        switch tier {
        case .narrow: return 6
        case .compact: return 8
        case .medium, .regular: return 10
        }
    }

    var stacksIncompleteDiffBanner: Bool {
        tier == .narrow || tier == .compact
    }

    var incompleteDiffBannerLineLimit: Int {
        stacksIncompleteDiffBanner ? 4 : 3
    }

    // MARK: - Resolution Footer

    var usesTwoRowFooter: Bool {
        tier != .regular
    }

    var reviewConfirmationLineLimit: Int {
        tier == .narrow ? 3 : 2
    }

    var footerHorizontalPadding: CGFloat {
        switch tier {
        case .narrow: return 10
        case .compact: return 12
        case .medium, .regular: return 14
        }
    }

    var footerVerticalPadding: CGFloat {
        switch tier {
        case .narrow: return 8
        case .compact: return 9
        case .medium, .regular: return 10
        }
    }

    var footerFontSize: CGFloat {
        tier == .narrow ? 11.5 : 12
    }

    var useDiskButtonTitle: String {
        tier == .narrow ? "Use Disk…" : "Use Disk Version…"
    }

    var saveReviewedButtonTitle: String {
        tier == .narrow ? "Save Reviewed" : "Save Reviewed Draft"
    }
}

// MARK: - Side-by-Side Conflict Resolution View

/// Real side-by-side conflict reconciliation UI comparing "Your draft" vs "On disk".
/// Allows copying or manually merging into the live draft and enforces explicit,
/// distinguishable resolution actions: review-gated "Save Reviewed Draft" (never
/// unconditional overwrite) and confirmation-gated "Use Disk Version…".
public struct EditorConflictView: View {
    @Binding public var draftText: String
    @Binding public var selection: EditorSelection
    public let documentID: String
    public let undoResetRevision: Int
    public let isEditable: Bool
    public let isSaving: Bool
    public let conflict: EditorConflictState
    public let themeSnapshot: ResolvedThemeSnapshot
    public let pendingCommand: EditorCommandRequest?
    public let onReturnToReaderShortcut: () -> Void
    public let onSaveAfterReview: (() -> Void)?
    public let onUseDiskVersion: (() -> Void)?

    @State private var displayMode: EditorConflictDisplayMode = .sideBySideMerge
    @State private var hasConfirmedReview = false
    @State private var isUseDiskConfirmationPresented = false
    @State private var isHunkStripExpanded = true
    @State private var copiedFeedbackLabel: String?
    @State private var copiedFeedbackToken = 0
    @State private var diffSnapshot: EditorConflictDiffSnapshot?
    @State private var diffGeneration = 0
    @State private var draftLineIndexCache = EditorLineIndexCache()
    @State private var diskLineIndexCache = EditorLineIndexCache()
    @State private var availableWidth: CGFloat = EditorConflictLayout.regularThreshold

    public init(
        draftText: Binding<String>,
        selection: Binding<EditorSelection>,
        documentID: String,
        undoResetRevision: Int = 0,
        isEditable: Bool = true,
        isSaving: Bool = false,
        conflict: EditorConflictState,
        themeSnapshot: ResolvedThemeSnapshot,
        pendingCommand: EditorCommandRequest? = nil,
        onReturnToReaderShortcut: @escaping () -> Void = {},
        onSaveAfterReview: (() -> Void)? = nil,
        onUseDiskVersion: (() -> Void)? = nil
    ) {
        self._draftText = draftText
        self._selection = selection
        self.documentID = documentID
        self.undoResetRevision = undoResetRevision
        self.isEditable = isEditable
        self.isSaving = isSaving
        self.conflict = conflict
        self.themeSnapshot = themeSnapshot
        self.pendingCommand = pendingCommand
        self.onReturnToReaderShortcut = onReturnToReaderShortcut
        self.onSaveAfterReview = onSaveAfterReview
        self.onUseDiskVersion = onUseDiskVersion
    }

    private static let reviewConfirmationLabel =
        "I’ve reviewed the differences between my draft and the file on disk"

    private var colors: ThemePaletteColors {
        themeSnapshot.colors
    }

    private var isDarkSurface: Bool {
        themeSnapshot.theme.appearance == .dark || colors.readerBackground.relativeLuminance < 0.35
    }

    private var diffPalette: ConflictDiffPalette {
        ConflictDiffPalette(isDark: isDarkSurface)
    }

    private var codeFontSize: CGFloat {
        max(11, min(18, CGFloat(themeSnapshot.typography.fontSize) * 0.86))
    }

    private var currentDiffPair: EditorConflictDiffPair {
        EditorConflictDiffPair(draftText: draftText, diskText: conflict.diskText)
    }

    private var canSaveReviewedDraft: Bool {
        hasConfirmedReview && !isSaving && onSaveAfterReview != nil
    }

    public var body: some View {
        let pair = currentDiffPair
        let activeDiff = diffSnapshot.flatMap { $0.matches(pair) ? $0 : nil }
        let layout = EditorConflictLayout(containerWidth: availableWidth)

        VStack(spacing: 0) {
            conflictHeaderBar(activeDiff: activeDiff, layout: layout)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            Group {
                switch displayMode {
                case .sideBySideMerge:
                    sideBySideMergeWorkspace(activeDiff: activeDiff, layout: layout)
                case .sideBySideDiff:
                    sideBySideDiffWorkspace(activeDiff: activeDiff, layout: layout)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            resolutionFooterBar(layout: layout)
        }
        .background(colors.readerBackground.swiftUIColor)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard newWidth > 0 else { return }
            let rounded = newWidth.rounded()
            if abs(rounded - availableWidth) >= 1 {
                availableWidth = rounded
            }
        }
        .task(id: pair) {
            await recomputeDiff(for: pair)
        }
        .task(id: copiedFeedbackToken) {
            guard copiedFeedbackToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            copiedFeedbackLabel = nil
        }
        .onChange(of: conflict) { _, _ in
            // Require fresh review whenever the disk revision changes again.
            hasConfirmedReview = false
        }
        .onChange(of: documentID) { _, _ in
            hasConfirmedReview = false
        }
        .confirmationDialog(
            "Use the version on disk?",
            isPresented: $isUseDiskConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Use Disk Version", role: .destructive) {
                onUseDiskVersion?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved draft changes will be discarded and replaced with the current file on disk.")
        }
    }

    // MARK: - Conflict Header Bar

    private func hasHeaderMetadata(activeDiff: EditorConflictDiffSnapshot?) -> Bool {
        let hasRevision = !(conflict.diskRevisionLabel?.isEmpty ?? true)
        return hasRevision || activeDiff != nil
    }

    private func conflictHeaderBar(
        activeDiff: EditorConflictDiffSnapshot?,
        layout: EditorConflictLayout
    ) -> some View {
        Group {
            if layout.usesTwoRowHeader {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        Text("File changed on disk")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)

                        Spacer(minLength: 4)

                        modePicker(layout: layout)
                    }

                    if hasHeaderMetadata(activeDiff: activeDiff) || copiedFeedbackLabel != nil {
                        HStack(alignment: .center, spacing: 6) {
                            if let rev = conflict.diskRevisionLabel, !rev.isEmpty {
                                diskRevisionBadge(rev)
                            }

                            if let activeDiff {
                                diffSummaryPills(snapshot: activeDiff)
                            }

                            Spacer(minLength: 4)

                            if let copiedFeedbackLabel {
                                Text(copiedFeedbackLabel)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(colors.accent.swiftUIColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .transition(.opacity)
                            }
                        }
                    }

                    if !conflict.reason.isEmpty {
                        Text(conflict.reason)
                            .font(.system(size: 11))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("File changed on disk")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(colors.text.swiftUIColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            if let rev = conflict.diskRevisionLabel, !rev.isEmpty {
                                diskRevisionBadge(rev)
                            }

                            if let activeDiff {
                                diffSummaryPills(snapshot: activeDiff)
                            }
                        }

                        Text(conflict.reason)
                            .font(.system(size: 11.5))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    if layout.tier == .regular {
                        if let copiedFeedbackLabel {
                            Text(copiedFeedbackLabel)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(colors.accent.swiftUIColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .transition(.opacity)
                        }

                        modePicker(layout: layout)
                    } else {
                        VStack(alignment: .trailing, spacing: 4) {
                            modePicker(layout: layout)

                            if let copiedFeedbackLabel {
                                Text(copiedFeedbackLabel)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(colors.accent.swiftUIColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .transition(.opacity)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, layout.headerHorizontalPadding)
        .padding(.vertical, layout.headerVerticalPadding)
        .background(Color.orange.opacity(isDarkSurface ? 0.14 : 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.conflict.header")
    }

    private func diskRevisionBadge(_ revision: String) -> some View {
        Text("Disk \(revision)")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(colors.readerBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
            )
            .layoutPriority(1)
    }

    private func diffSummaryPills(snapshot: EditorConflictDiffSnapshot) -> some View {
        let summary = snapshot.result.summary
        return HStack(spacing: 5) {
            if !summary.hasChanges {
                Text("Matches disk")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(diffPalette.diskAccent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(diffPalette.diskBackground)
                    )
            } else if snapshot.isIncompleteComparison {
                Text("Partial comparison")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            } else if summary.hasLineEndingOnlyChanges {
                Text("Line endings differ")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            } else {
                let hunkWord = summary.totalHunks == 1 ? "difference" : "differences"
                Text("\(summary.totalHunks) \(hunkWord)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }
        }
        .layoutPriority(2)
    }

    private func modePicker(layout: EditorConflictLayout) -> some View {
        HStack(spacing: 2) {
            ForEach(EditorConflictDisplayMode.allCases) { mode in
                let isSelected = (displayMode == mode)
                let label = layout.usesCompactModePickerLabels ? mode.compactTitle : mode.title
                Button {
                    displayMode = mode
                } label: {
                    Text(label)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, layout.usesCompactModePickerLabels ? 7 : 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help(mode.title)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.readerBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
    }

    // MARK: - Side-by-Side Merge Workspace

    private func sideBySideMergeWorkspace(
        activeDiff: EditorConflictDiffSnapshot?,
        layout: EditorConflictLayout
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                draftColumn(layout: layout)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(width: 1)

                diskColumn(layout: layout)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let activeDiff {
                if activeDiff.canMergeHunks {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)

                    mergeHunkStrip(snapshot: activeDiff, layout: layout)
                } else if let guidance = activeDiff.incompleteComparisonGuidance {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)

                    incompleteComparisonStrip(guidance: guidance, layout: layout)
                }
            }
        }
    }

    private func draftColumn(layout: EditorConflictLayout) -> some View {
        VStack(spacing: 0) {
            draftPaneHeader(layout: layout)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            EditorTextViewBridge(
                text: $draftText,
                selection: $selection,
                documentID: documentID,
                undoResetRevision: undoResetRevision,
                isEditable: isEditable,
                themeSnapshot: themeSnapshot,
                centerColumnWidth: false,
                accessibilityLabel: "Your draft, editable Markdown source",
                pendingCommand: pendingCommand,
                // Never unconditionally overwrite during conflict on Cmd+S.
                onSaveShortcut: {},
                onReturnToReaderShortcut: onReturnToReaderShortcut
            )
        }
    }

    private func draftPaneHeader(layout: EditorConflictLayout) -> some View {
        HStack(spacing: layout.usesTwoRowHeader ? 6 : 8) {
            Text("Your draft")
                .font(.system(size: layout.usesTwoRowHeader ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(layout.showsPaneRoleBadges ? "Your draft" : "Your draft, editable")

            if layout.showsPaneRoleBadges {
                Text("Editable")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colors.accent.swiftUIColor.opacity(0.14))
                    )
            }

            Spacer(minLength: 4)

            if layout.showsPaneLineMetrics {
                let metrics = draftLineIndexCache.cursorMetrics(for: draftText, selection: selection)
                Text(
                    layout.usesCompactCursorMetric
                        ? "Ln \(metrics.line):\(metrics.column)"
                        : "Ln \(metrics.line), Col \(metrics.column)"
                )
                .font(.system(size: layout.usesCompactCursorMetric ? 10 : 10.5, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Line \(metrics.line), Column \(metrics.column)")
            }

            paneCopyButton(
                title: layout.draftCopyButtonTitle,
                iconOnly: layout.usesIconOnlyPaneCopyButtons,
                helpText: "Copy your current draft to the clipboard",
                accessibilityLabel: "Copy your draft"
            ) {
                copyToPasteboard(draftText, label: "Copied your draft")
            }
        }
        .padding(.horizontal, layout.paneHeaderHorizontalPadding)
        .padding(.vertical, layout.paneHeaderVerticalPadding)
        .frame(minHeight: layout.paneHeaderMinHeight)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var diskLineCount: Int {
        guard !conflict.diskText.isEmpty else { return 1 }
        let index = diskLineIndexCache.lineIndex(for: conflict.diskText)
        return conflict.diskText.utf8.last == 0x0A ? max(1, index.lineCount - 1) : index.lineCount
    }

    private func diskColumn(layout: EditorConflictLayout) -> some View {
        VStack(spacing: 0) {
            diskPaneHeader(layout: layout)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            EditorReadOnlySourceView(
                text: conflict.diskText,
                themeSnapshot: themeSnapshot,
                accessibilityLabel: "On disk, read-only Markdown source"
            )
        }
    }

    private func diskPaneHeader(layout: EditorConflictLayout) -> some View {
        HStack(spacing: layout.usesTwoRowHeader ? 6 : 8) {
            Text("On disk")
                .font(.system(size: layout.usesTwoRowHeader ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(layout.showsPaneRoleBadges ? "On disk" : "On disk, read-only")

            if layout.showsPaneRoleBadges {
                Text("Read-only")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }

            Spacer(minLength: 4)

            if layout.showsPaneLineMetrics {
                let diskLines = max(1, diskLineCount)
                Text("\(diskLines) lines")
                    .font(.system(size: layout.usesCompactCursorMetric ? 10 : 10.5, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            paneCopyButton(
                title: layout.diskCopyButtonTitle,
                iconOnly: layout.usesIconOnlyPaneCopyButtons,
                helpText: "Copy the entire on-disk file to the clipboard",
                accessibilityLabel: "Copy on-disk version"
            ) {
                copyToPasteboard(conflict.diskText, label: "Copied on-disk version")
            }
        }
        .padding(.horizontal, layout.paneHeaderHorizontalPadding)
        .padding(.vertical, layout.paneHeaderVerticalPadding)
        .frame(minHeight: layout.paneHeaderMinHeight)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func paneCopyButton(
        title: String,
        iconOnly: Bool,
        helpText: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .frame(minWidth: 20, minHeight: 16)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                } else {
                    Label(title, systemImage: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(colors.readerBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }

    private func mergeHunkStrip(
        snapshot: EditorConflictDiffSnapshot,
        layout: EditorConflictLayout
    ) -> some View {
        let hunks = snapshot.result.hunks
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    isHunkStripExpanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isHunkStripExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Changed Sections (\(hunks.count))")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(colors.text.swiftUIColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isHunkStripExpanded ? "Collapse changed sections" : "Expand changed sections")

                if layout.showsHunkStripGuidance {
                    Text(layout.hunkStripGuidanceText)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, layout.hunkStripHorizontalPadding)
            .padding(.vertical, 6)
            .background(colors.windowBackground.swiftUIColor)

            if isHunkStripExpanded {
                ScrollView(.horizontal, showsIndicators: hunks.count > 1 || !layout.usesTwoRowHunkChip) {
                    HStack(spacing: 8) {
                        ForEach(hunks) { hunk in
                            hunkQuickMergeChip(
                                hunk: hunk,
                                snapshot: snapshot,
                                hunkCount: hunks.count,
                                layout: layout
                            )
                        }
                    }
                    .padding(.horizontal, layout.hunkStripHorizontalPadding)
                    .padding(.bottom, 8)
                }
                .background(colors.windowBackground.swiftUIColor)
            }
        }
    }

    private func hunkQuickMergeChip(
        hunk: DiffHunk,
        snapshot: EditorConflictDiffSnapshot,
        hunkCount: Int,
        layout: EditorConflictLayout
    ) -> some View {
        let diskSnippet = EditorConflictMerger.diskCopyText(for: hunk)
        let title = hunk.sectionHeading ?? "Change \(hunk.index + 1)"

        return Group {
            if layout.usesTwoRowHunkChip {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 6) {
                        Text(hunk.headerRangeLabel)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 6)

                        if !diskSnippet.isEmpty {
                            hunkChipCopyButton(
                                hunkIndex: hunk.index,
                                iconOnly: layout.usesIconOnlyHunkCopyButton
                            ) {
                                copyToPasteboard(diskSnippet, label: "Copied disk change \(hunk.index + 1)")
                            }
                        }

                        if isEditable && snapshot.canMergeHunks {
                            hunkChipMergeButton(
                                title: layout.hunkMergeButtonTitle,
                                hunkIndex: hunk.index
                            ) {
                                applyDiskHunk(hunk, from: snapshot)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text(hunk.headerRangeLabel)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(maxWidth: layout.tier == .medium ? 260 : 340, alignment: .leading)

                    if !diskSnippet.isEmpty {
                        hunkChipCopyButton(
                            hunkIndex: hunk.index,
                            iconOnly: false
                        ) {
                            copyToPasteboard(diskSnippet, label: "Copied disk change \(hunk.index + 1)")
                        }
                    }

                    if isEditable && snapshot.canMergeHunks {
                        hunkChipMergeButton(
                            title: layout.hunkMergeButtonTitle,
                            hunkIndex: hunk.index
                        ) {
                            applyDiskHunk(hunk, from: snapshot)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, layout.usesTwoRowHunkChip ? 9 : 10)
        .padding(.vertical, 6)
        .frame(width: layout.compactHunkChipWidth(hunkCount: hunkCount), alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.readerBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func hunkChipCopyButton(
        hunkIndex: Int,
        iconOnly: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .frame(minWidth: 18, minHeight: 15)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                } else {
                    Text("Copy")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(colors.readerBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .help("Copy the on-disk lines from this section to the clipboard")
        .accessibilityLabel("Copy on-disk text for change \(hunkIndex + 1)")
    }

    private func hunkChipMergeButton(
        title: String,
        hunkIndex: Int,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(colors.accent.swiftUIColor.opacity(0.14))
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .help("Apply the on-disk lines for this section into your draft (undoable)")
        .accessibilityLabel("Merge on-disk change \(hunkIndex + 1) into your draft")
    }

    private func incompleteComparisonStrip(
        guidance: String,
        layout: EditorConflictLayout
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(guidance)
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(layout.usesTwoRowHeader ? 3 : 2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, layout.hunkStripHorizontalPadding)
        .padding(.vertical, 7)
        .background(colors.windowBackground.swiftUIColor)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("editor.conflict.incompleteComparisonNotice")
    }

    // MARK: - Side-by-Side Diff Workspace

    @ViewBuilder
    private func sideBySideDiffWorkspace(
        activeDiff: EditorConflictDiffSnapshot?,
        layout: EditorConflictLayout
    ) -> some View {
        if let snapshot = activeDiff {
            let result = snapshot.result
            if !result.summary.hasChanges {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)
                    Text("Your draft matches the file on disk")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .multilineTextAlignment(.center)
                    Text("No line differences remain between your draft and the on-disk version.")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else if result.hunks.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(
                        result.summary.hasLineEndingOnlyChanges
                            ? "Only line endings differ"
                            : "Full side-by-side source recommended"
                    )
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .multilineTextAlignment(.center)
                    Text(
                        snapshot.incompleteComparisonGuidance
                            ?? result.fallbackMessage
                            ?? "Compare and edit the full source side by side in Side-by-Side Merge."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    Button("Open Side-by-Side Merge") {
                        displayMode = .sideBySideMerge
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: layout.usesTwoRowDiffCardHeader ? 10 : 14) {
                        if let guidance = snapshot.incompleteComparisonGuidance {
                            incompleteDiffBanner(guidance: guidance, layout: layout)
                        }
                        ForEach(result.hunks) { hunk in
                            conflictDiffHunkCard(hunk: hunk, snapshot: snapshot, layout: layout)
                        }
                    }
                    .padding(layout.diffWorkspacePadding)
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text("Comparing your draft with the file on disk…")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func incompleteDiffBanner(
        guidance: String,
        layout: EditorConflictLayout
    ) -> some View {
        Group {
            if layout.stacksIncompleteDiffBanner {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        Text(guidance)
                            .font(.system(size: 11.5))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(layout.incompleteDiffBannerLineLimit)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack {
                        Spacer(minLength: 0)
                        Button(layout.tier == .narrow ? "Merge View" : "Side-by-Side Merge") {
                            displayMode = .sideBySideMerge
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Open Side-by-Side Merge")
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)

                    Text(guidance)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(layout.incompleteDiffBannerLineLimit)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    Button("Side-by-Side Merge") {
                        displayMode = .sideBySideMerge
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, layout.usesTwoRowDiffCardHeader ? 10 : 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.conflict.diffIncompleteBanner")
    }

    private func conflictDiffHunkCard(
        hunk: DiffHunk,
        snapshot: EditorConflictDiffSnapshot,
        layout: EditorConflictLayout
    ) -> some View {
        let rows = buildSplitRows(from: hunk.lines)
        let diskCopy = EditorConflictMerger.diskCopyText(for: hunk)
        let canMerge = isEditable && snapshot.canMergeHunks
        let canCopyDisk = snapshot.canMergeHunks && !diskCopy.isEmpty

        return VStack(spacing: 0) {
            Group {
                if layout.usesTwoRowDiffCardHeader {
                    VStack(alignment: .leading, spacing: 5) {
                        if let heading = hunk.sectionHeading, !heading.isEmpty {
                            Text(heading)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(colors.text.swiftUIColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        HStack(spacing: 6) {
                            Text(hunk.headerRangeLabel)
                                .font(.system(size: layout.tier == .narrow ? 10.5 : 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 6)

                            diffCardActionButtons(
                                hunk: hunk,
                                snapshot: snapshot,
                                diskCopy: diskCopy,
                                canCopyDisk: canCopyDisk,
                                canMerge: canMerge,
                                layout: layout
                            )
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(hunk.headerRangeLabel)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        if let heading = hunk.sectionHeading, !heading.isEmpty {
                            Text(heading)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(colors.text.swiftUIColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 8)

                        diffCardActionButtons(
                            hunk: hunk,
                            snapshot: snapshot,
                            diskCopy: diskCopy,
                            canCopyDisk: canCopyDisk,
                            canMerge: canMerge,
                            layout: layout
                        )
                    }
                }
            }
            .padding(.horizontal, layout.usesTwoRowDiffCardHeader ? 10 : 12)
            .padding(.vertical, 7)
            .background(colors.tableHeaderBackground.swiftUIColor)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            // Column headers: Your draft vs On disk
            HStack(spacing: 0) {
                Text("Your draft")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, layout.diffColumnHeaderHorizontalPadding)
                    .padding(.vertical, 4)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(width: 1)

                Text("On disk")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, layout.diffColumnHeaderHorizontalPadding)
                    .padding(.vertical, 4)
            }
            .background(colors.windowBackground.swiftUIColor.opacity(0.6))

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 0) {
                    diffSplitCell(line: row.draftLine, isDraftSide: true, layout: layout)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(width: 1)

                    diffSplitCell(line: row.diskLine, isDraftSide: false, layout: layout)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func diffCardActionButtons(
        hunk: DiffHunk,
        snapshot: EditorConflictDiffSnapshot,
        diskCopy: String,
        canCopyDisk: Bool,
        canMerge: Bool,
        layout: EditorConflictLayout
    ) -> some View {
        if canCopyDisk {
            Button {
                copyToPasteboard(diskCopy, label: "Copied disk change \(hunk.index + 1)")
            } label: {
                Group {
                    if layout.diffCardCopyButtonTitle.isEmpty {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .frame(minWidth: 18, minHeight: 15)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                    } else {
                        Label(layout.diffCardCopyButtonTitle, systemImage: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(colors.readerBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .help("Copy the on-disk lines from this section to the clipboard")
            .accessibilityLabel("Copy on-disk text for change \(hunk.index + 1)")
        }

        if canMerge {
            Button {
                applyDiskHunk(hunk, from: snapshot)
            } label: {
                Label(layout.diffCardMergeButtonTitle, systemImage: "arrow.left.to.line")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(colors.accent.swiftUIColor.opacity(0.14))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .help("Apply the on-disk lines for this section into your draft (undoable)")
            .accessibilityLabel("Merge on-disk change \(hunk.index + 1) into your draft")
        }
    }

    @ViewBuilder
    private func diffSplitCell(
        line: DiffLine?,
        isDraftSide: Bool,
        layout: EditorConflictLayout
    ) -> some View {
        if let line {
            let lineNum = isDraftSide ? line.priorLineNumber : line.currentLineNumber
            let bg: Color = {
                switch line.kind {
                case .removed: return diffPalette.draftBackground
                case .added: return diffPalette.diskBackground
                case .context: return Color.clear
                }
            }()
            let stripe: Color = {
                switch line.kind {
                case .removed: return diffPalette.draftAccent
                case .added: return diffPalette.diskAccent
                case .context: return Color.clear
                }
            }()

            HStack(alignment: .top, spacing: 0) {
                Rectangle()
                    .fill(stripe)
                    .frame(width: 3)

                Text(lineNum.map(String.init) ?? "")
                    .font(.system(size: max(10, codeFontSize - 2), design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.8))
                    .lineLimit(1)
                    .frame(width: layout.diffLineNumberWidth, alignment: .trailing)
                    .padding(.horizontal, layout.diffLineNumberHorizontalPadding)
                    .padding(.vertical, 3)

                Text(attributedDiffLine(line))
                    .font(.system(size: codeFontSize, design: .monospaced))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, layout.tier == .narrow ? 4 : 8)
                    .padding(.vertical, 3)
            }
            .background(bg)
        } else {
            Rectangle()
                .fill(colors.windowBackground.swiftUIColor.opacity(0.32))
                .frame(minHeight: codeFontSize + 8)
        }
    }

    // MARK: - Explicit Resolution Footer

    private func resolutionFooterBar(layout: EditorConflictLayout) -> some View {
        Group {
            if layout.usesTwoRowFooter {
                VStack(alignment: .leading, spacing: 8) {
                    reviewConfirmationToggle(layout: layout)

                    HStack(spacing: layout.tier == .narrow ? 8 : 10) {
                        Spacer(minLength: 0)
                        resolutionActionButtons(layout: layout)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    reviewConfirmationToggle(layout: layout)

                    Spacer(minLength: 8)

                    HStack(spacing: 10) {
                        resolutionActionButtons(layout: layout)
                    }
                }
            }
        }
        .padding(.horizontal, layout.footerHorizontalPadding)
        .padding(.vertical, layout.footerVerticalPadding)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func reviewConfirmationToggle(layout: EditorConflictLayout) -> some View {
        Toggle(isOn: $hasConfirmedReview) {
            Text(Self.reviewConfirmationLabel)
                .font(.system(size: layout.footerFontSize, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .multilineTextAlignment(.leading)
                .lineLimit(layout.reviewConfirmationLineLimit)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox)
        .accessibilityIdentifier("editor.conflict.reviewCheckbox")
        .accessibilityLabel(Self.reviewConfirmationLabel)
        .accessibilityHint("Required before saving your draft over the changed file on disk")
    }

    @ViewBuilder
    private func resolutionActionButtons(layout: EditorConflictLayout) -> some View {
        Button(role: .destructive) {
            isUseDiskConfirmationPresented = true
        } label: {
            Label(layout.useDiskButtonTitle, systemImage: "arrow.uturn.backward")
                .font(.system(size: layout.footerFontSize, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.bordered)
        .tint(.red)
        .disabled(isSaving || onUseDiskVersion == nil)
        .fixedSize(horizontal: true, vertical: false)
        .help("Discard your unsaved draft after confirmation and load the version on disk")
        .accessibilityIdentifier("editor.conflict.useDiskButton")
        .accessibilityLabel("Use Disk Version")
        .accessibilityHint("Asks for confirmation before replacing your draft with the file on disk")

        Button {
            onSaveAfterReview?()
        } label: {
            if isSaving {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Saving…")
                        .font(.system(size: layout.footerFontSize, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Label(layout.saveReviewedButtonTitle, systemImage: "checkmark.circle.fill")
                    .font(.system(size: layout.footerFontSize, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(colors.accent.swiftUIColor)
        .disabled(!canSaveReviewedDraft)
        .fixedSize(horizontal: true, vertical: false)
        .help(
            hasConfirmedReview
                ? "Write your reviewed draft to disk"
                : "Confirm that you reviewed the differences above before saving"
        )
        .accessibilityIdentifier("editor.conflict.saveReviewedButton")
        .accessibilityLabel("Save Reviewed Draft")
        .accessibilityHint(
            hasConfirmedReview
                ? "Writes your reconciled draft to disk"
                : "Disabled until you check the review confirmation box"
        )
    }

    // MARK: - Actions & Diff Helpers

    private func applyDiskHunk(_ hunk: DiffHunk, from snapshot: EditorConflictDiffSnapshot) {
        guard isEditable,
              diffSnapshot == snapshot,
              snapshot.canMergeHunks,
              let merged = EditorConflictMerger.applyDiskHunk(
                  hunk,
                  from: snapshot,
                  toDraft: draftText,
                  diskText: conflict.diskText
              ) else {
            return
        }
        diffGeneration += 1
        diffSnapshot = nil
        draftText = merged
        selection = selection.clamped(to: merged)
    }

    private func copyToPasteboard(_ text: String, label: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(EditorSourceNormalizer.normalizeToLF(text), forType: .string)
        copiedFeedbackLabel = label
        copiedFeedbackToken += 1
    }

    private func attributedDiffLine(_ line: DiffLine) -> AttributedString {
        let display = line.displayText.isEmpty ? " " : line.displayText
        var attributed = AttributedString(display)
        guard !line.inlineHighlights.isEmpty, !line.displayText.isEmpty else {
            return attributed
        }

        let highlightColor: Color
        switch line.kind {
        case .added:
            highlightColor = diffPalette.diskInlineHighlight
        case .removed:
            highlightColor = diffPalette.draftInlineHighlight
        case .context:
            return attributed
        }

        let utf16View = display.utf16
        let utf16Length = utf16View.count
        for span in line.inlineHighlights {
            let startOffset = min(max(0, span.location), utf16Length)
            let endOffset = min(max(startOffset, span.location + span.length), utf16Length)
            guard endOffset > startOffset else { continue }
            let startIdx = utf16View.index(utf16View.startIndex, offsetBy: startOffset)
            let endIdx = utf16View.index(utf16View.startIndex, offsetBy: endOffset)
            if let lower = AttributedString.Index(startIdx, within: attributed),
               let upper = AttributedString.Index(endIdx, within: attributed),
               lower < upper {
                attributed[lower..<upper].backgroundColor = highlightColor
            }
        }
        return attributed
    }

    private struct SplitConflictRow: Identifiable {
        let id: String
        let draftLine: DiffLine?
        let diskLine: DiffLine?
    }

    private func buildSplitRows(from lines: [DiffLine]) -> [SplitConflictRow] {
        var rows: [SplitConflictRow] = []
        var i = 0
        while i < lines.count {
            if lines[i].kind == .context {
                rows.append(SplitConflictRow(id: "c-\(lines[i].id)", draftLine: lines[i], diskLine: lines[i]))
                i += 1
            } else {
                var draftOnly: [DiffLine] = []
                var diskOnly: [DiffLine] = []
                while i < lines.count && lines[i].kind == .removed {
                    draftOnly.append(lines[i])
                    i += 1
                }
                while i < lines.count && lines[i].kind == .added {
                    diskOnly.append(lines[i])
                    i += 1
                }
                let count = max(draftOnly.count, diskOnly.count)
                for idx in 0..<count {
                    let left = idx < draftOnly.count ? draftOnly[idx] : nil
                    let right = idx < diskOnly.count ? diskOnly[idx] : nil
                    rows.append(
                        SplitConflictRow(
                            id: "c-\(left?.id ?? "nil")-\(right?.id ?? "nil")-\(idx)",
                            draftLine: left,
                            diskLine: right
                        )
                    )
                }
            }
        }
        return rows
    }

    private func recomputeDiff(for pair: EditorConflictDiffPair) async {
        if let diffSnapshot, diffSnapshot.matches(pair) {
            return
        }

        diffGeneration += 1
        let generation = diffGeneration
        diffSnapshot = nil

        let computedSnapshot = await Task.detached(priority: .userInitiated) {
            let computed = DocumentDiffEngine.diff(
                prior: pair.draftText,
                current: pair.diskText,
                format: .markdown,
                limits: .default
            )
            return EditorConflictDiffSnapshot(inputPair: pair, result: computed)
        }.value

        guard !Task.isCancelled,
              generation == diffGeneration,
              currentDiffPair == pair else {
            return
        }

        diffSnapshot = computedSnapshot
    }
}

// MARK: - Supporting Private Types

private struct ConflictDiffPalette {
    let draftBackground: Color
    let draftInlineHighlight: Color
    let draftAccent: Color
    let diskBackground: Color
    let diskInlineHighlight: Color
    let diskAccent: Color

    init(isDark: Bool) {
        if isDark {
            self.draftBackground = Color(.sRGB, red: 0.82, green: 0.45, blue: 0.14, opacity: 0.22)
            self.draftInlineHighlight = Color(.sRGB, red: 0.92, green: 0.56, blue: 0.20, opacity: 0.36)
            self.draftAccent = Color(.sRGB, red: 0.98, green: 0.68, blue: 0.32, opacity: 1.0)
            self.diskBackground = Color(.sRGB, red: 0.12, green: 0.54, blue: 0.30, opacity: 0.20)
            self.diskInlineHighlight = Color(.sRGB, red: 0.18, green: 0.72, blue: 0.42, opacity: 0.36)
            self.diskAccent = Color(.sRGB, red: 0.36, green: 0.86, blue: 0.56, opacity: 1.0)
        } else {
            self.draftBackground = Color(.sRGB, red: 0.84, green: 0.46, blue: 0.10, opacity: 0.11)
            self.draftInlineHighlight = Color(.sRGB, red: 0.86, green: 0.48, blue: 0.12, opacity: 0.24)
            self.draftAccent = Color(.sRGB, red: 0.72, green: 0.36, blue: 0.06, opacity: 1.0)
            self.diskBackground = Color(.sRGB, red: 0.10, green: 0.56, blue: 0.28, opacity: 0.11)
            self.diskInlineHighlight = Color(.sRGB, red: 0.10, green: 0.62, blue: 0.30, opacity: 0.25)
            self.diskAccent = Color(.sRGB, red: 0.08, green: 0.48, blue: 0.24, opacity: 1.0)
        }
    }
}
