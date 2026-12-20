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

        VStack(spacing: 0) {
            conflictHeaderBar(activeDiff: activeDiff)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            Group {
                switch displayMode {
                case .sideBySideMerge:
                    sideBySideMergeWorkspace(activeDiff: activeDiff)
                case .sideBySideDiff:
                    sideBySideDiffWorkspace(activeDiff: activeDiff)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            resolutionFooterBar
        }
        .background(colors.readerBackground.swiftUIColor)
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

    private func conflictHeaderBar(activeDiff: EditorConflictDiffSnapshot?) -> some View {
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

                    if let rev = conflict.diskRevisionLabel, !rev.isEmpty {
                        Text("Disk \(rev)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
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

            if let copiedFeedbackLabel {
                Text(copiedFeedbackLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .transition(.opacity)
            }

            modePicker
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(isDarkSurface ? 0.14 : 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.conflict.header")
    }

    private func diffSummaryPills(snapshot: EditorConflictDiffSnapshot) -> some View {
        let summary = snapshot.result.summary
        return HStack(spacing: 5) {
            if !summary.hasChanges {
                Text("Matches disk")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(diffPalette.diskAccent)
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
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(EditorConflictDisplayMode.allCases) { mode in
                let isSelected = (displayMode == mode)
                Button {
                    displayMode = mode
                } label: {
                    Text(mode.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
                        )
                }
                .buttonStyle(.plain)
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
    }

    // MARK: - Side-by-Side Merge Workspace

    private func sideBySideMergeWorkspace(activeDiff: EditorConflictDiffSnapshot?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                draftColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(width: 1)

                diskColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let activeDiff {
                if activeDiff.canMergeHunks {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)

                    mergeHunkStrip(snapshot: activeDiff)
                } else if let guidance = activeDiff.incompleteComparisonGuidance {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)

                    incompleteComparisonStrip(guidance: guidance)
                }
            }
        }
    }

    private var draftColumn: some View {
        let metrics = draftLineIndexCache.cursorMetrics(for: draftText, selection: selection)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Your draft")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text("Editable")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(colors.accent.swiftUIColor.opacity(0.14))
                    )

                Spacer(minLength: 6)

                Text("Ln \(metrics.line), Col \(metrics.column)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                Button {
                    copyToPasteboard(draftText, label: "Copied your draft")
                } label: {
                    Label("Copy Draft", systemImage: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Copy your current draft to the clipboard")
                .accessibilityLabel("Copy your draft")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(colors.windowBackground.swiftUIColor)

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

    private var diskLineCount: Int {
        guard !conflict.diskText.isEmpty else { return 1 }
        let index = diskLineIndexCache.lineIndex(for: conflict.diskText)
        return conflict.diskText.utf8.last == 0x0A ? max(1, index.lineCount - 1) : index.lineCount
    }

    private var diskColumn: some View {
        let diskLines = diskLineCount
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("On disk")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text("Read-only")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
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

                Spacer(minLength: 6)

                Text("\(max(1, diskLines)) lines")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                Button {
                    copyToPasteboard(conflict.diskText, label: "Copied on-disk version")
                } label: {
                    Label("Copy On Disk", systemImage: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Copy the entire on-disk file to the clipboard")
                .accessibilityLabel("Copy on-disk version")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(colors.windowBackground.swiftUIColor)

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

    private func mergeHunkStrip(snapshot: EditorConflictDiffSnapshot) -> some View {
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
                    }
                    .foregroundStyle(colors.text.swiftUIColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isHunkStripExpanded ? "Collapse changed sections" : "Expand changed sections")

                Text("Copy or merge individual disk changes into your draft, or edit directly on the left.")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(colors.windowBackground.swiftUIColor)

            if isHunkStripExpanded {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 8) {
                        ForEach(hunks) { hunk in
                            hunkQuickMergeChip(hunk: hunk, snapshot: snapshot)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .background(colors.windowBackground.swiftUIColor)
            }
        }
    }

    private func hunkQuickMergeChip(hunk: DiffHunk, snapshot: EditorConflictDiffSnapshot) -> some View {
        let diskSnippet = EditorConflictMerger.diskCopyText(for: hunk)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(hunk.sectionHeading ?? "Change \(hunk.index + 1)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Text(hunk.headerRangeLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }

            if !diskSnippet.isEmpty {
                Button {
                    copyToPasteboard(diskSnippet, label: "Copied disk change \(hunk.index + 1)")
                } label: {
                    Text("Copy")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Copy the on-disk lines from this section to the clipboard")
                .accessibilityLabel("Copy on-disk text for change \(hunk.index + 1)")
            }

            if isEditable && snapshot.canMergeHunks {
                Button {
                    applyDiskHunk(hunk, from: snapshot)
                } label: {
                    Text("Merge into Draft")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.accent.swiftUIColor.opacity(0.14))
                        )
                }
                .buttonStyle(.plain)
                .help("Apply the on-disk lines for this section into your draft (undoable)")
                .accessibilityLabel("Merge on-disk change \(hunk.index + 1) into your draft")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.readerBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func incompleteComparisonStrip(guidance: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(guidance)
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.windowBackground.swiftUIColor)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("editor.conflict.incompleteComparisonNotice")
    }

    // MARK: - Side-by-Side Diff Workspace

    @ViewBuilder
    private func sideBySideDiffWorkspace(activeDiff: EditorConflictDiffSnapshot?) -> some View {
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
                    Text("No line differences remain between your draft and the on-disk version.")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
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
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let guidance = snapshot.incompleteComparisonGuidance {
                            incompleteDiffBanner(guidance: guidance)
                        }
                        ForEach(result.hunks) { hunk in
                            conflictDiffHunkCard(hunk: hunk, snapshot: snapshot)
                        }
                    }
                    .padding(16)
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

    private func incompleteDiffBanner(guidance: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(guidance)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button("Side-by-Side Merge") {
                displayMode = .sideBySideMerge
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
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

    private func conflictDiffHunkCard(hunk: DiffHunk, snapshot: EditorConflictDiffSnapshot) -> some View {
        let rows = buildSplitRows(from: hunk.lines)
        let diskCopy = EditorConflictMerger.diskCopyText(for: hunk)
        let canMerge = isEditable && snapshot.canMergeHunks

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(hunk.headerRangeLabel)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                if let heading = hunk.sectionHeading, !heading.isEmpty {
                    Text(heading)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if snapshot.canMergeHunks && !diskCopy.isEmpty {
                    Button {
                        copyToPasteboard(diskCopy, label: "Copied disk change \(hunk.index + 1)")
                    } label: {
                        Label("Copy On Disk", systemImage: "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(colors.readerBackground.swiftUIColor)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                if canMerge {
                    Button {
                        applyDiskHunk(hunk, from: snapshot)
                    } label: {
                        Label("Merge into Draft", systemImage: "arrow.left.to.line")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(colors.accent.swiftUIColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(colors.accent.swiftUIColor.opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(width: 1)

                Text("On disk")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            .background(colors.windowBackground.swiftUIColor.opacity(0.6))

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 0) {
                    diffSplitCell(line: row.draftLine, isDraftSide: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(width: 1)

                    diffSplitCell(line: row.diskLine, isDraftSide: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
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
    private func diffSplitCell(line: DiffLine?, isDraftSide: Bool) -> some View {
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
                    .frame(width: 34, alignment: .trailing)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)

                Text(attributedDiffLine(line))
                    .font(.system(size: codeFontSize, design: .monospaced))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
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

    private var resolutionFooterBar: some View {
        HStack(alignment: .center, spacing: 14) {
            Toggle(isOn: $hasConfirmedReview) {
                Text("I’ve reviewed the differences between my draft and the file on disk")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("editor.conflict.reviewCheckbox")
            .accessibilityHint("Required before saving your draft over the changed file on disk")

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                Button(role: .destructive) {
                    isUseDiskConfirmationPresented = true
                } label: {
                    Label("Use Disk Version…", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(isSaving || onUseDiskVersion == nil)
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
                                .font(.system(size: 12, weight: .semibold))
                        }
                    } else {
                        Label("Save Reviewed Draft", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(colors.accent.swiftUIColor)
                .disabled(!canSaveReviewedDraft)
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
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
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
