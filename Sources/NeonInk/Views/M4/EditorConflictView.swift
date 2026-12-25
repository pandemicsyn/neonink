import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import Observation
import SwiftUI

// MARK: - Coalesced, Cancellable Conflict Diff Scheduler

/// Coordinates nonblocking conflict diff computation with typing debounce, real cancellation
/// propagation into the background worker, and exact UTF-8 stale guards while preserving
/// the last snapshot on screen so editors and header pills never jitter during edits.
@MainActor
@Observable
final class EditorConflictDiffScheduler {
    private(set) var snapshot: EditorConflictDiffSnapshot?
    private var snapshotInput: ConflictDiffTrigger?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var immediateNextDiffRequested = false
    private let debounceDuration: Duration

    init(debounceDuration: Duration = .milliseconds(220)) {
        self.debounceDuration = debounceDuration
    }

    isolated deinit {
        activeTask?.cancel()
    }

    func requestImmediateNextDiff() {
        immediateNextDiffRequested = true
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    func isSnapshotFresh(draftText: String, diskText: String) -> Bool {
        guard let snapshotInput else { return false }
        return EditorTextComparison.isExactUTF8Equal(snapshotInput.draftText, draftText)
            && isDiskFresh(diskText: diskText)
    }

    func isDiskFresh(diskText: String) -> Bool {
        guard let snapshotInput else { return false }
        return EditorTextComparison.isExactUTF8Equal(snapshotInput.diskText, diskText)
    }

    @discardableResult
    func schedule(documentID: String, draftText: String, diskText: String) -> Task<Void, Never> {
        cancelActive()
        let input = ConflictDiffTrigger(documentID: documentID, draftText: draftText, diskText: diskText)
        if snapshotInput?.documentID != documentID {
            snapshot = nil
            snapshotInput = nil
        }
        let delay = !immediateNextDiffRequested && isDiskFresh(diskText: diskText) ? debounceDuration : .zero
        immediateNextDiffRequested = false
        // Reverting to the displayed text cancels pending work without launching a diff.
        guard snapshotInput != input else { return Task {} }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let pair = EditorConflictDiffPair(draftText: draftText, diskText: diskText)
            guard !Task.isCancelled else { return }
            guard let result = try? DocumentDiffEngine.diff(
                prior: pair.draftText,
                current: pair.diskText,
                checkCancellation: Task.checkCancellation
            ) else { return }
            guard !Task.isCancelled else { return }
            let computed = EditorConflictDiffSnapshot(inputPair: pair, result: result)
            await self?.publish(computed, for: input)
        }
        activeTask = task
        return task
    }

    private func publish(_ computed: EditorConflictDiffSnapshot, for input: ConflictDiffTrigger) {
        // Cancellation and publication are serialized on the main actor.
        guard !Task.isCancelled else { return }
        snapshotInput = input
        snapshot = computed
    }
}

// MARK: - Side-by-Side Conflict Resolution View

/// Real side-by-side conflict reconciliation UI comparing "Your draft" vs "Saved file".
/// Allows copying or manually merging into the live draft and enforces explicit,
/// distinguishable resolution actions: review-gated "Save Draft to File" (never
/// unconditional overwrite) and confirmation-gated "Discard Draft and Use Saved File…".
public struct EditorConflictView: View {
    @Binding public var draftText: String
    @Binding public var selection: EditorSelection
    private let fileName: String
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
    @State private var undoController: EditorUndoController
    private let onCommandHandled: ((Int) -> Void)?

    @State private var displayMode: EditorConflictDisplayMode = .sideBySideDiff
    @State private var cursor = ChangeCursor()
    @State private var appliedChange: (title: String, text: String)?
    @State private var hasConfirmedReview = false
    @State private var isUseDiskConfirmationPresented = false
    @State private var copiedFeedbackLabel: String?
    @State private var copiedFeedbackToken = 0
    @State private var diffScheduler = EditorConflictDiffScheduler()
    @State private var draftLineIndexCache = EditorLineIndexCache()
    @State private var diskLineIndexCache = EditorLineIndexCache()
    @State private var availableWidth: CGFloat = EditorConflictLayout.regularThreshold

    public init(
        draftText: Binding<String>,
        selection: Binding<EditorSelection>,
        documentID: String,
        fileName: String,
        undoResetRevision: Int = 0,
        isEditable: Bool = true,
        isSaving: Bool = false,
        conflict: EditorConflictState,
        themeSnapshot: ResolvedThemeSnapshot,
        pendingCommand: EditorCommandRequest? = nil,
        undoController: EditorUndoController? = nil,
        onCommandHandled: ((Int) -> Void)? = nil,
        onReturnToReaderShortcut: @escaping () -> Void = {},
        onSaveAfterReview: (() -> Void)? = nil,
        onUseDiskVersion: (() -> Void)? = nil
    ) {
        self._draftText = draftText
        self._selection = selection
        self.documentID = documentID
        self.fileName = fileName
        self.undoResetRevision = undoResetRevision
        self.isEditable = isEditable
        self.isSaving = isSaving
        self.conflict = conflict
        self.themeSnapshot = themeSnapshot
        self.pendingCommand = pendingCommand
        self._undoController = State(initialValue: undoController ?? EditorUndoController())
        self.onCommandHandled = onCommandHandled
        self.onReturnToReaderShortcut = onReturnToReaderShortcut
        self.onSaveAfterReview = onSaveAfterReview
        self.onUseDiskVersion = onUseDiskVersion
    }

    private static let reviewConfirmationLabel =
        "I reviewed these changes"

    private var colors: ThemePaletteColors {
        themeSnapshot.colors
    }

    private var diffPalette: ConflictDiffPalette {
        ConflictDiffPalette(isDark: themeSnapshot.isDarkSurface)
    }

    private var codeFontSize: CGFloat {
        max(11, min(18, CGFloat(themeSnapshot.typography.fontSize) * 0.86))
    }

    private var canSaveReviewedDraft: Bool {
        hasConfirmedReview && !isSaving && onSaveAfterReview != nil &&
            diffScheduler.isSnapshotFresh(draftText: draftText, diskText: conflict.diskText)
    }

    public var body: some View {
        let diffTrigger = ConflictDiffTrigger(
            documentID: documentID,
            draftText: draftText,
            diskText: conflict.diskText
        )
        let displayedDiff = diffScheduler.snapshot
        let isDiffFresh = diffScheduler.isSnapshotFresh(
            draftText: draftText,
            diskText: conflict.diskText
        )
        let isDiskFresh = diffScheduler.isDiskFresh(diskText: conflict.diskText)
        let layout = EditorConflictLayout(containerWidth: availableWidth)

        VStack(spacing: 0) {
            conflictHeaderBar(
                displayedDiff: displayedDiff,
                isDiffFresh: isDiffFresh,
                layout: layout
            )

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            Group {
                switch displayMode {
                case .sideBySideMerge:
                    sideBySideMergeWorkspace(layout: layout)
                case .sideBySideDiff:
                    VStack(spacing: 0) {
                        if isEditable {
                            HStack(spacing: 8) {
                                if let appliedChange {
                                    let count = displayedDiff?.result.hunks.count ?? 0
                                    Text(isDiffFresh ? "Applied change from saved file · \(appliedChange.title) · \(count) remaining" : "Applied change from saved file · Updating…")
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                                Button("Undo", systemImage: "arrow.uturn.backward") {
                                    diffScheduler.requestImmediateNextDiff()
                                    undoController.undoManager.undo()
                                }
                                .keyboardShortcut("z", modifiers: .command)
                                .disabled(!undoController.undoManager.canUndo)
                                Button("Redo", systemImage: "arrow.uturn.forward") {
                                    diffScheduler.requestImmediateNextDiff()
                                    undoController.undoManager.redo()
                                }
                                .keyboardShortcut("z", modifiers: [.command, .shift])
                                .disabled(!undoController.undoManager.canRedo)
                            }.disabled(isSaving).font(.callout).controlSize(.small)
                                .padding(.horizontal, 12).padding(.vertical, 5)
                        }
                        sideBySideDiffWorkspace(
                            displayedDiff: displayedDiff,
                            isDiffFresh: isDiffFresh,
                            isDiskFresh: isDiskFresh,
                            layout: layout
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            resolutionFooterBar(layout: layout)
        }
        .background(colors.readerBackground.swiftUIColor)
        .onAppear {
            bindDetachedUndoHandler()
            // Diff can be the first surface mounted after recovering a draft.
            // Create the very same TextKit buffer Edit Draft will attach later.
            let view = undoController.ensureTextView(accessibilityLabel: "Draft", themeSnapshot: themeSnapshot)
            view.isEditable = isEditable
            undoController.resetIfNeeded(documentID: documentID, undoResetRevision: undoResetRevision,
                                         text: draftText, selection: selection)
        }
        .onDisappear {
            undoController.onDetachedUndoRedo = nil
            diffScheduler.cancelActive()
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard newWidth > 0 else { return }
            let rounded = newWidth.rounded()
            if abs(rounded - availableWidth) >= 1 {
                availableWidth = rounded
            }
        }
        .onChange(of: diffTrigger, initial: true) { _, diffTrigger in
            hasConfirmedReview = false
            if let appliedChange, !EditorTextComparison.isExactUTF8Equal(appliedChange.text, draftText) {
                self.appliedChange = nil
            }
            diffScheduler.schedule(
                documentID: diffTrigger.documentID,
                draftText: diffTrigger.draftText,
                diskText: diffTrigger.diskText
            )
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
            isUseDiskConfirmationPresented = false
            appliedChange = nil
            cursor = ChangeCursor()
            displayMode = .sideBySideDiff
        }
        .onChange(of: documentID) { _, newDocumentID in
            hasConfirmedReview = false
            undoController.resetIfNeeded(
                documentID: newDocumentID,
                undoResetRevision: undoResetRevision,
                text: draftText,
                selection: selection
            )
        }
        .onChange(of: undoResetRevision) { _, newRevision in
            undoController.resetIfNeeded(
                documentID: documentID,
                undoResetRevision: newRevision,
                text: draftText,
                selection: selection
            )
        }
        .confirmationDialog(
            "Discard your draft of “\(fileName)”?",
            isPresented: $isUseDiskConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Discard Draft and Use Saved File", role: .destructive) {
                onUseDiskVersion?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You’ll lose your unsaved edits. Neon Ink will open the saved file.")
        }
    }

    private func bindDetachedUndoHandler() {
        undoController.onDetachedUndoRedo = { [_draftText, _selection] updatedText, updatedSelection in
            if !EditorTextComparison.isExactUTF8Equal(_draftText.wrappedValue, updatedText) {
                _draftText.wrappedValue = updatedText
            }
            if _selection.wrappedValue != updatedSelection {
                _selection.wrappedValue = updatedSelection
            }
        }
    }

    // MARK: - Conflict Header Bar

    private var hasVersionBadge: Bool {
        conflict.diskModifiedAt != nil || !(conflict.diskRevisionLabel?.isEmpty ?? true)
    }

    private func hasHeaderMetadata(displayedDiff: EditorConflictDiffSnapshot?) -> Bool {
        hasVersionBadge || displayedDiff != nil
    }

    private func conflictHeaderBar(
        displayedDiff: EditorConflictDiffSnapshot?,
        isDiffFresh: Bool,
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

                        Text("Saved file changed")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)

                        Spacer(minLength: 4)

                        modePicker(layout: layout)
                    }

                    if hasHeaderMetadata(displayedDiff: displayedDiff) || copiedFeedbackLabel != nil {
                        HStack(alignment: .center, spacing: 6) {
                            if hasVersionBadge {
                                savedVersionBadge()
                            }

                            if let displayedDiff {
                                diffSummaryPills(snapshot: displayedDiff, isFresh: isDiffFresh)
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
                            Text("Saved file changed")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(colors.text.swiftUIColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            if hasVersionBadge {
                                savedVersionBadge()
                            }

                            if let displayedDiff {
                                diffSummaryPills(snapshot: displayedDiff, isFresh: isDiffFresh)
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
        .background(Color.orange.opacity(themeSnapshot.isDarkSurface ? 0.14 : 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.conflict.header")
    }

    static func savedVersionBadgeTitle(
        modifiedAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let modifiedAt else { return "Saved version" }
        var localCalendar = calendar
        localCalendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = localCalendar.isDate(modifiedAt, inSameDayAs: now) ? .none : .short
        formatter.timeStyle = .short
        return "Saved \(formatter.string(from: modifiedAt))"
    }

    static func savedVersionDetails(
        modifiedAt: Date?,
        revisionLabel: String?,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        var parts: [String] = []
        if let modifiedAt {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            parts.append("Saved \(formatter.string(from: modifiedAt))")
        }
        if let revisionLabel, !revisionLabel.isEmpty {
            parts.append("Version \(revisionLabel)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func savedVersionBadge() -> some View {
        let title = Self.savedVersionBadgeTitle(modifiedAt: conflict.diskModifiedAt)
        let details = Self.savedVersionDetails(
            modifiedAt: conflict.diskModifiedAt,
            revisionLabel: conflict.diskRevisionLabel
        )
        return Text(title)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .editorChromeSurface(
                fill: colors.readerBackground.swiftUIColor,
                border: colors.border.swiftUIColor,
                cornerRadius: 4
            )
            .help(details ?? title)
            .accessibilityLabel(title)
            .accessibilityHint(details ?? "")
            .layoutPriority(1)
    }

    private func diffSummaryPills(
        snapshot: EditorConflictDiffSnapshot,
        isFresh: Bool
    ) -> some View {
        let summary = snapshot.result.summary
        return HStack(spacing: 5) {
            if !summary.hasChanges {
                Text("Matches saved file")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(diffPalette.diskAccent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .editorChromeSurface(fill: diffPalette.diskBackground, cornerRadius: 4)
            } else if snapshot.isIncompleteComparison {
                neutralSummaryBadge("Some changes aren’t shown")
            } else if summary.hasLineEndingOnlyChanges {
                neutralSummaryBadge("Line endings differ")
            } else {
                let hunkWord = summary.totalHunks == 1 ? "difference" : "differences"
                neutralSummaryBadge("\(summary.totalHunks) \(hunkWord)")
            }
        }
        .opacity(isFresh ? 1.0 : 0.65)
        .layoutPriority(2)
    }

    private func neutralSummaryBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .editorChromeSurface(
                fill: colors.readerBackground.swiftUIColor,
                border: colors.border.swiftUIColor,
                cornerRadius: 4
            )
    }

    private func modePicker(layout: EditorConflictLayout) -> some View {
        Picker("Conflict view", selection: $displayMode) {
            ForEach(EditorConflictDisplayMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented).labelsHidden()
        .controlSize(layout.usesCompactModePickerLabels ? .small : .regular)
        .fixedSize().layoutPriority(2)
        .accessibilityIdentifier("editor.conflict.mode")
    }

    // MARK: - Side-by-Side Merge Workspace

    private func sideBySideMergeWorkspace(layout: EditorConflictLayout) -> some View {
        HStack(spacing: 0) {
            draftColumn(layout: layout).frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            diskColumn(layout: layout).frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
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
                undoController: undoController,
                onCommandHandled: onCommandHandled,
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
                accessibilityLabel: "Saved file, read-only Markdown source"
            )
        }
    }

    private func diskPaneHeader(layout: EditorConflictLayout) -> some View {
        HStack(spacing: layout.usesTwoRowHeader ? 6 : 8) {
            Text("Saved file")
                .font(.system(size: layout.usesTwoRowHeader ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(layout.showsPaneRoleBadges ? "Saved file" : "Saved file, read-only")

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
                Text(diskLines == 1 ? "1 line" : "\(diskLines) lines")
                    .font(.system(size: layout.usesCompactCursorMetric ? 10 : 10.5, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            paneCopyButton(
                title: layout.diskCopyButtonTitle,
                iconOnly: layout.usesIconOnlyPaneCopyButtons,
                helpText: "Copy the entire saved file to the clipboard",
                accessibilityLabel: "Copy saved version"
            ) {
                copyToPasteboard(conflict.diskText, label: "Copied saved version")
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
            if iconOnly {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .frame(minWidth: 20, minHeight: 16)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            } else {
                Label(title, systemImage: "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
            }
        }
        .buttonStyle(EditorChromeButtonStyle.neutral(colors: colors))
        .fixedSize(horizontal: true, vertical: false)
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - Side-by-Side Diff Workspace

    @ViewBuilder
    private func sideBySideDiffWorkspace(
        displayedDiff: EditorConflictDiffSnapshot?,
        isDiffFresh: Bool,
        isDiskFresh: Bool,
        layout: EditorConflictLayout
    ) -> some View {
        if let snapshot = displayedDiff {
            let result = snapshot.result
            if !result.summary.hasChanges {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "equal.circle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)
                    Text("Your draft matches the saved file")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .multilineTextAlignment(.center)
                    Text("No line differences remain between your draft and the saved version.")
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
                            : "Some changes aren’t shown"
                    )
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .multilineTextAlignment(.center)
                    Text(
                        snapshot.incompleteComparisonGuidance
                            ?? result.fallbackMessage
                            ?? "Compare and edit the full source side by side in Edit Draft."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    Button("Edit Draft") {
                        displayMode = .sideBySideMerge
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollViewReader { proxy in
                    VStack(spacing: 0) {
                        ChangeNavigator(hunks: result.hunks, cursor: $cursor,
                                        scroll: { proxy.scrollTo($0, anchor: .center) }, focusFirst: true)
                            .padding(.horizontal, 14).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 0) {
                            Text("Your draft").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Saved file").frame(maxWidth: .infinity, alignment: .leading)
                        }.font(.callout.weight(.medium)).padding(.horizontal, 20).padding(.vertical, 5)
                        Divider()
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                if let guidance = snapshot.incompleteComparisonGuidance {
                                    incompleteDiffBanner(guidance: guidance, layout: layout)
                                }
                                ForEach(result.hunks) { hunk in
                                    conflictDiffHunkCard(
                                        hunk: hunk,
                                        snapshot: snapshot,
                                        isFresh: isDiffFresh,
                                        isDiskFresh: isDiskFresh,
                                        layout: layout
                                    )
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                                        hunk.id == result.hunks[cursor.clamped(to: result.hunks.count)].id
                                            ? colors.accent.swiftUIColor.opacity(0.7) : Color.clear
                                    ))
                                    .id(hunk.id)
                                }
                            }.padding(layout.diffWorkspacePadding)
                        }
                        .onChange(of: result.hunks.count) {
                            cursor.index = cursor.clamped(to: result.hunks.count)
                            proxy.scrollTo(result.hunks[cursor.index].id, anchor: .center)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text("Comparing your draft with the saved file…")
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
                        Button("Edit Draft") {
                            displayMode = .sideBySideMerge
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Edit Draft")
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

                    Button("Edit Draft") {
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
        .editorChromeSurface(
            fill: colors.windowBackground.swiftUIColor,
            border: colors.border.swiftUIColor,
            cornerRadius: 8
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.conflict.diffIncompleteBanner")
    }

    private func conflictDiffHunkCard(
        hunk: DiffHunk,
        snapshot: EditorConflictDiffSnapshot,
        isFresh: Bool,
        isDiskFresh: Bool,
        layout: EditorConflictLayout
    ) -> some View {
        let rows = buildSplitRows(from: hunk.lines)
        let diskCopy = EditorConflictMerger.diskCopyText(for: hunk)
        let canMerge = isEditable && snapshot.canMergeHunks
        let canCopyDisk = snapshot.canMergeHunks && !diskCopy.isEmpty

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(hunk.changeTitle).font(.callout.weight(.semibold)).lineLimit(1)
                ChangeRangeDetails(hunk: hunk)
                Spacer(minLength: 0)
                diffCardActionButtons(hunk: hunk, snapshot: snapshot, diskCopy: diskCopy,
                                      canCopyDisk: canCopyDisk, canMerge: canMerge, isFresh: isFresh,
                                      isDiskFresh: isDiskFresh, layout: layout)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(colors.tableHeaderBackground.swiftUIColor)
            Divider()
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
        isFresh: Bool,
        isDiskFresh: Bool,
        layout: EditorConflictLayout
    ) -> some View {
        if canCopyDisk {
            Button {
                copyToPasteboard(diskCopy, label: "Copied saved change \(hunk.index + 1)")
            } label: {
                if layout.diffCardCopyButtonTitle.isEmpty {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(minWidth: 18, minHeight: 15)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                } else {
                    Label(layout.diffCardCopyButtonTitle, systemImage: "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                }
            }
            .buttonStyle(EditorChromeButtonStyle.neutral(colors: colors))
            .disabled(!isDiskFresh)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .help("Copy the saved lines from this section to the clipboard")
            .accessibilityLabel("Copy saved text for change \(hunk.index + 1)")
        }

        if canMerge {
            Button {
                applyDiskHunk(hunk, from: snapshot)
            } label: {
                Label(layout.diffCardMergeButtonTitle, systemImage: "arrow.left.to.line")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            }
            .buttonStyle(EditorChromeButtonStyle.tinted(tint: colors.accent.swiftUIColor))
            .disabled(!isFresh)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .help(
                isFresh
                    ? "Apply the saved lines for this section to your draft (undoable)"
                    : "Updating differences…"
            )
            .accessibilityLabel("Apply saved change \(hunk.index + 1) to your draft")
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
        let save = HStack(spacing: 8) {
            reviewConfirmationToggle(layout: layout)
            Spacer(minLength: 0)
            saveReviewedButton(layout: layout)
        }
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    discardDraftButton(layout: layout)
                    Divider().frame(height: 18)
                    save.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    save
                    discardDraftButton(layout: layout)
                }
            }
            Text("Saving replaces the saved file with your draft.").font(.caption).foregroundStyle(.secondary)
            if !hasConfirmedReview {
                Text("Confirm you’ve reviewed the changes to save.").font(.caption).foregroundStyle(.secondary)
            } else if !canSaveReviewedDraft && !isSaving {
                Text("Waiting for the current comparison…").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, layout.footerHorizontalPadding).padding(.vertical, layout.footerVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        .accessibilityHint("Confirm your review before replacing the saved file")
    }

    private func discardDraftButton(layout: EditorConflictLayout) -> some View {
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
        .help("Discard your unsaved draft after confirmation and load the saved file")
        .accessibilityIdentifier("editor.conflict.useDiskButton")
        .accessibilityLabel("Discard Draft and Use Saved File")
        .accessibilityHint("Asks for confirmation before replacing your draft with the saved file")
    }

    private func saveReviewedButton(layout: EditorConflictLayout) -> some View {
        Button {
            guard canSaveReviewedDraft else { return }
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
                ? "Replace the saved file with your draft"
                : "Confirm that you reviewed the differences above before saving"
        )
        .accessibilityIdentifier("editor.conflict.saveReviewedButton")
        .accessibilityLabel("Save Draft to File")
        .accessibilityHint(
            hasConfirmedReview
                ? "Replaces the saved file with your draft"
                : "Disabled until you check the review confirmation box"
        )
    }

    // MARK: - Actions & Diff Helpers

    private func applyDiskHunk(_ hunk: DiffHunk, from snapshot: EditorConflictDiffSnapshot) {
        guard isEditable,
              let currentSnapshot = diffScheduler.snapshot,
              currentSnapshot == snapshot,
              !isSaving,
              let merged = EditorConflictMerger.applyDiskHunk(
                  hunk,
                  from: snapshot,
                  toDraft: draftText,
                  diskText: conflict.diskText
              ) else {
            return
        }

        let clampedSelection = selection.clamped(to: merged)
        guard undoController.mergeDiskChange(
            currentText: draftText,
            to: merged,
            selection: clampedSelection,
            documentID: documentID,
            undoResetRevision: undoResetRevision
        ) else { return }
        cursor.index = hunk.index
        appliedChange = (hunk.changeTitle, merged)
        hasConfirmedReview = false
        diffScheduler.requestImmediateNextDiff()
        draftText = merged
        selection = clampedSelection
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
}

// MARK: - Supporting Private Types

private struct ConflictDiffTrigger: Equatable {
    let documentID: String
    let draftText: String
    let diskText: String

    static func == (lhs: ConflictDiffTrigger, rhs: ConflictDiffTrigger) -> Bool {
        lhs.documentID == rhs.documentID
            && EditorTextComparison.isExactUTF8Equal(lhs.draftText, rhs.draftText)
            && EditorTextComparison.isExactUTF8Equal(lhs.diskText, rhs.diskText)
    }
}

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
