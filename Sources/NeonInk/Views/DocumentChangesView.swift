import NeonInkCore
import NeonInkRendering
import SwiftUI

public enum DocumentChangesDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    case unified
    case split

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .unified: return "Unified"
        case .split: return "Split"
        }
    }
}

/// Compares a Markdown or HTML revision with the last read or pinned review baseline.
/// Has no dependency on `AppStore` so it can be embedded
/// as a sheet, split pane, inspector drawer, or standalone preview window.
public struct DocumentChangesView: View {
    public let title: String
    public let relativePath: String?
    public let format: DocumentFormat
    public let priorText: String
    public let currentText: String
    private let priorRevisionID: String?
    private let currentRevisionID: String?
    public let priorLabel: String
    public let currentLabel: String
    public let themeSnapshot: ResolvedThemeSnapshot
    public let limits: DocumentDiffLimits
    public let onJumpToCurrentLine: ((Int, Int?) -> Void)?
    public let onClose: (() -> Void)?

    @State private var cursor = ChangeCursor()
    @State private var showReportSource = false
    public let pair: DocumentComparisonPair
    public let alternateComparison: (title: String, open: () -> Void)?
    @State private var displayStyle: DocumentChangesDisplayStyle
    @State private var diffResult: DocumentDiffResult?
    private let diffTaskKey: DiffInputKey
    @State private var computedInputKey: DiffInputKey?

    private static let synchronousDiffByteThreshold: Int = 256 * 1024

    public init(
        title: String,
        relativePath: String? = nil,
        format: DocumentFormat = .markdown,
        priorText: String,
        currentText: String,
        priorRevisionID: String? = nil,
        currentRevisionID: String? = nil,
        priorLabel: String = "Last Read",
        currentLabel: String = "Current Revision",
        themeSnapshot: ResolvedThemeSnapshot,
        limits: DocumentDiffLimits = .default,
        initialStyle: DocumentChangesDisplayStyle = .unified,
        precomputedDiff: DocumentDiffResult? = nil,
        onJumpToCurrentLine: ((Int, Int?) -> Void)? = nil,
        pair: DocumentComparisonPair = .lastRead,
        alternateComparison: (title: String, open: () -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.title = title
        self.relativePath = relativePath
        self.format = format
        self.priorText = priorText
        self.currentText = currentText
        self.priorRevisionID = priorRevisionID
        self.currentRevisionID = currentRevisionID
        self.priorLabel = priorLabel
        self.currentLabel = currentLabel
        self.themeSnapshot = themeSnapshot
        self.limits = limits
        self.onJumpToCurrentLine = onJumpToCurrentLine
        self.onClose = onClose
        self.pair = pair
        self.alternateComparison = alternateComparison
        self._displayStyle = State(initialValue: initialStyle)

        let initialKey = DiffInputKey(prior: priorText, current: currentText, format: format, limits: limits)
        self.diffTaskKey = initialKey

        if let precomputedDiff {
            self._diffResult = State(initialValue: precomputedDiff)
            self._computedInputKey = State(initialValue: initialKey)
        } else if initialKey.priorBytes + initialKey.currentBytes <= Self.synchronousDiffByteThreshold {
            let computed = DocumentDiffEngine.diff(
                prior: priorText,
                current: currentText,
                format: format,
                limits: limits
            )
            self._diffResult = State(initialValue: computed)
            self._computedInputKey = State(initialValue: initialKey)
        } else {
            self._diffResult = State(initialValue: nil)
            self._computedInputKey = State(initialValue: nil)
        }
    }

    private var colors: ThemePaletteColors {
        themeSnapshot.colors
    }

    private var isDarkSurface: Bool {
        themeSnapshot.isDarkSurface
    }

    private var diffPalette: AdaptiveDiffPalette {
        AdaptiveDiffPalette(isDark: isDarkSurface)
    }

    private var codeFontSize: CGFloat {
        max(11, min(18, CGFloat(themeSnapshot.typography.fontSize) * 0.84))
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if let result = diffResult {
                if let bannerMessage = result.comparisonBanner(showReportSource: showReportSource) {
                    infoBanner(
                        message: bannerMessage,
                        isWarning: result.isTruncated || result.isBoundedFallback
                    )
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)
                }

                if format == .html, result.summary.hasChanges {
                    // Retain the isolated pages and their scroll positions while inspecting source.
                    ZStack {
                        ReportComparisonView(priorText: priorText, currentText: currentText, priorLabel: priorLabel,
                                             currentLabel: currentLabel, priorID: priorRevisionID, currentID: currentRevisionID,
                                             active: !showReportSource) {
                            showReportSource = true
                        }
                        .id(diffTaskKey)
                        .opacity(showReportSource ? 0 : 1)
                        .allowsHitTesting(!showReportSource)
                        .accessibilityHidden(showReportSource)
                        .disabled(showReportSource)
                        if showReportSource {
                            VStack(spacing: 0) {
                                if displayStyle == .unified || result.hunks.isEmpty {
                                    Text("\(priorLabel) → \(currentLabel)")
                                        .font(.callout.weight(.medium)).padding(.top, 9)
                                        .help("\(priorRevisionID ?? priorLabel) → \(currentRevisionID ?? currentLabel)")
                                }
                                contentArea(for: result)
                            }
                        }
                    }
                } else {
                    contentArea(for: result)
                }
            } else {
                computingState
            }
        }
        .background(colors.readerBackground.swiftUIColor)
        .environment(\.colorScheme, isDarkSurface ? .dark : .light)
        .task(id: diffTaskKey) {
            await recomputeIfNeeded()
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        let titleBlock = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)

                Text(format.badgeLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(colors.accent.swiftUIColor.opacity(0.14))
                    )
                    .accessibilityHidden(true)
            }

            HStack(spacing: 6) {
                if let relativePath, !relativePath.isEmpty {
                    Text(relativePath)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Text("·")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)
                }

                Text("\(priorLabel) → \(currentLabel)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
            }
        }

        let controls = HStack(spacing: 10) {
            if let result = diffResult, result.summary.hasChanges {
                summaryBadges(summary: result.summary)
                if !result.hunks.isEmpty { stylePicker }
            }
        }
        .fixedSize()

        let closeButton = Group {
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor.opacity(0.6))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Close Changes View (Esc)")
                .accessibilityLabel("Close Changes View")
            }
        }

        return HStack(alignment: format == .html ? .center : .top, spacing: 12) {
            if format == .html, let result = diffResult, result.summary.hasChanges {
                Text(relativePath ?? title)
                    .font(.headline).lineLimit(1).truncationMode(.head)
                    .accessibilityAddTraits(.isHeader)
                    .help(relativePath ?? title)
                Spacer(minLength: 8)
                Picker("Compare HTML revisions", selection: $showReportSource) {
                    Text("Rendered").tag(false)
                    Text(result.summary.totalHunks == 0 ? "Source" : "Source · \(result.summary.totalHunks)")
                        .accessibilityLabel(ReportComparisonView.sourceLabel(count: result.summary.totalHunks)).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        titleBlock
                        Spacer(minLength: 8)
                        controls
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        titleBlock
                        controls
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            closeButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func summaryBadges(summary: DocumentChangeSummary) -> some View {
        HStack(spacing: 6) {
            if summary.addedLines > 0 {
                Text("+\(summary.addedLines)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(diffPalette.addedAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(diffPalette.addedBackground)
                    )
                    .accessibilityLabel(summary.addedLines == 1 ? "1 line added" : "\(summary.addedLines) lines added")
            }

            if summary.removedLines > 0 {
                Text("-\(summary.removedLines)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(diffPalette.removedAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(diffPalette.removedBackground)
                    )
                    .accessibilityLabel(summary.removedLines == 1 ? "1 line removed" : "\(summary.removedLines) lines removed")
            }

            if summary.totalHunks > 0 {
                let hunkWord = summary.totalHunks == 1 ? "change" : "changes"
                Text("\(summary.totalHunks) \(hunkWord)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
            }
        }
    }

    private var stylePicker: some View {
        Picker("Diff layout", selection: $displayStyle) {
            ForEach(DocumentChangesDisplayStyle.allCases) { style in
                Text(style.title).tag(style)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Diff layout")
    }

    private func infoBanner(message: String, isWarning: Bool) -> some View {
        let tint: Color = isWarning ? .orange : colors.accent.swiftUIColor
        return HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tint.opacity(isDarkSurface ? 0.16 : 0.10))
    }

    // MARK: - Main Content

    private var computingState: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Comparing revisions…")
                .font(.system(size: 12.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func contentArea(for result: DocumentDiffResult) -> some View {
        if !result.summary.hasChanges {
            emptyUnchangedState
        } else if result.hunks.isEmpty {
            if result.summary.hasLineEndingOnlyChanges {
                lineEndingOnlyState
            } else {
                boundedSummaryOnlyState(result: result)
            }
        } else {
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    HStack {
                        if format == .html { stylePicker }
                        ChangeNavigator(hunks: result.hunks, cursor: $cursor) { id in
                            proxy.scrollTo(id, anchor: .center)
                        }
                        Spacer()
                        if let onJumpToCurrentLine {
                            Button("Show in \(format.changeJumpDestination)", systemImage: "arrow.up.right.square") {
                                let hunk = result.hunks[cursor.clamped(to: result.hunks.count)]
                                onJumpToCurrentLine(hunk.jumpTargetCurrentLineNumber, hunk.jumpTargetCurrentUTF16Offset)
                            }.controlSize(.small)
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                    if displayStyle == .split {
                        HStack(spacing: 0) {
                            Text(priorLabel).help(priorRevisionID ?? priorLabel).frame(maxWidth: .infinity, alignment: .leading)
                            Text(currentLabel).help(currentRevisionID ?? currentLabel).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.callout.weight(.medium)).padding(.horizontal, 26).padding(.bottom, 7)
                    }
                    Divider()
                    ScrollView([.vertical]) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(result.hunks) { hunk in
                                hunkCard(hunk: hunk)
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                                        hunk.id == result.hunks[cursor.clamped(to: result.hunks.count)].id
                                            ? colors.accent.swiftUIColor.opacity(0.65) : Color.clear
                                    ))
                                    .id(hunk.id)
                            }

                            if result.summary.omittedHunks > 0 {
                                omittedHunksFooter(omittedCount: result.summary.omittedHunks)
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: displayStyle) {
                        proxy.scrollTo(result.hunks[cursor.clamped(to: result.hunks.count)].id, anchor: .center)
                    }
                }
            }
        }
    }

    private func hunkCard(hunk: DiffHunk) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(hunk.changeTitle).font(.callout.weight(.semibold)).lineLimit(1)
                ChangeRangeDetails(hunk: hunk)
                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    if hunk.addedCount > 0 {
                        Text("+\(hunk.addedCount)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(diffPalette.addedAccent)
                    }
                    if hunk.removedCount > 0 {
                        Text("-\(hunk.removedCount)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(diffPalette.removedAccent)
                    }
                }

                if let onJumpToCurrentLine {
                    Button("Show in \(format.changeJumpDestination)", systemImage: "arrow.up.right.square") {
                        onJumpToCurrentLine(hunk.jumpTargetCurrentLineNumber, hunk.jumpTargetCurrentUTF16Offset)
                    }.labelStyle(.iconOnly).buttonStyle(.plain)
                        .help("Show in \(format.changeJumpDestination) · line \(hunk.jumpTargetCurrentLineNumber)")
                        .accessibilityLabel("Show line \(hunk.jumpTargetCurrentLineNumber) in \(format.changeJumpDestination)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(colors.tableHeaderBackground.swiftUIColor)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            switch displayStyle {
            case .unified:
                unifiedHunkBody(hunk: hunk)
            case .split:
                splitHunkBody(hunk: hunk)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func unifiedHunkBody(hunk: DiffHunk) -> some View {
        VStack(spacing: 0) {
            ForEach(hunk.lines) { line in
                unifiedDiffRow(line: line)
            }
        }
        .background(colors.readerBackground.swiftUIColor)
    }

    private func unifiedDiffRow(line: DiffLine) -> some View {
        let rowBg = backgroundColor(for: line.kind)
        let stripeColor = stripeColor(for: line.kind)
        let marker = markerSymbol(for: line.kind)

        return HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(stripeColor)
                .frame(width: 3)

            HStack(spacing: 4) {
                Text(line.priorLineNumber.map(String.init) ?? "")
                    .frame(width: 34, alignment: .trailing)
                Text(line.currentLineNumber.map(String.init) ?? "")
                    .frame(width: 34, alignment: .trailing)
            }
            .font(.system(size: max(10, codeFontSize - 2), weight: .regular, design: .monospaced))
            .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.8))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(colors.windowBackground.swiftUIColor.opacity(0.45))

            Text(marker)
                .font(.system(size: codeFontSize, weight: .bold, design: .monospaced))
                .foregroundStyle(markerColor(for: line.kind))
                .frame(width: 18, alignment: .center)
                .padding(.vertical, 3)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(
                    DiffInlineHighlightRenderer.attributedText(
                        for: line,
                        addedHighlight: diffPalette.addedInlineHighlight,
                        removedHighlight: diffPalette.removedInlineHighlight
                    )
                )
                .font(.system(size: codeFontSize, weight: .regular, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                if line.isClipped {
                    Text("clipped")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(colors.border.swiftUIColor.opacity(0.4))
                        )
                }
            }
            .padding(.trailing, 10)
            .padding(.vertical, 3)
        }
        .background(rowBg)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityDescription(for: line, lineNumber: line.currentLineNumber ?? line.priorLineNumber))
    }

    // MARK: - Split (Side-by-Side) Body

    private func splitHunkBody(hunk: DiffHunk) -> some View {
        let rows = SplitDiffRow.build(from: hunk.lines, idPrefix: "s")
        return VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 0) {
                    splitCell(line: row.left, isLeft: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(width: 1)

                    splitCell(line: row.right, isLeft: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(colors.readerBackground.swiftUIColor)
    }

    @ViewBuilder
    private func splitCell(line: DiffLine?, isLeft: Bool) -> some View {
        if let line {
            let lineNum = isLeft ? line.priorLineNumber : line.currentLineNumber
            HStack(alignment: .top, spacing: 0) {
                Rectangle()
                    .fill(stripeColor(for: line.kind))
                    .frame(width: 3)

                Text(lineNum.map(String.init) ?? "")
                    .font(.system(size: max(10, codeFontSize - 2), weight: .regular, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.8))
                    .frame(width: 34, alignment: .trailing)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)

                Text(
                    DiffInlineHighlightRenderer.attributedText(
                        for: line,
                        addedHighlight: diffPalette.addedInlineHighlight,
                        removedHighlight: diffPalette.removedInlineHighlight
                    )
                )
                .font(.system(size: codeFontSize, weight: .regular, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
                .padding(.vertical, 3)
            }
            .background(backgroundColor(for: line.kind))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityDescription(for: line, lineNumber: lineNum))
        } else {
            Rectangle()
                .fill(colors.windowBackground.swiftUIColor.opacity(0.32))
                .frame(minHeight: codeFontSize + 8)
        }
    }

    static func accessibilityDescription(for line: DiffLine, lineNumber: Int?) -> String {
        let kindLabel: String
        switch line.kind {
        case .added:
            kindLabel = "Added"
        case .removed:
            kindLabel = "Removed"
        case .context:
            kindLabel = "Unchanged"
        }
        let linePrefix = lineNumber.map { "\(kindLabel), line \($0)" } ?? kindLabel
        let trimmed = line.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "\(linePrefix), blank line"
        }
        return "\(linePrefix): \(line.displayText)"
    }

    // MARK: - Empty / Summary States

    private var emptyUnchangedState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "equal.circle").font(.largeTitle).foregroundStyle(.secondary)
            Text(pair == .reviewBaseline ? "Same text as the review version" : "These versions have the same text")
                .font(.headline)
            Text(pair == .draft ? "Your changes match the saved file. Approval is unchanged." :
                "The revision identifiers differ, but the text matches. Approval is unchanged.")
                .foregroundStyle(.secondary)
            if let alternateComparison {
                Button(alternateComparison.title, action: alternateComparison.open)
            }
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    private var lineEndingOnlyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "arrow.left.arrow.right.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text("Line endings changed")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Text("The text on each line is the same.")
                .font(.system(size: 12.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func boundedSummaryOnlyState(result: DocumentDiffResult) -> some View {
        let summary = result.summary
        return VStack(spacing: 14) {
            Spacer()
            Image(systemName: "doc.badge.ellipsis")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text("File too large for full inline comparison")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Text(result.fallbackMessage ?? "Showing revision size summary to keep the reader responsive.")
                .font(.system(size: 12.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            HStack(spacing: 16) {
                metricPill(label: priorLabel, value: formatByteCount(summary.priorBytes))
                metricPill(label: currentLabel, value: formatByteCount(summary.currentBytes))
                metricPill(label: "Delta", value: formatSignedByteDelta(summary.byteDelta))
            }
            .padding(.top, 4)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func metricPill(label: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func omittedHunksFooter(omittedCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Text("\(omittedCount) additional changed \(omittedCount == 1 ? "section" : "sections") omitted to keep scrolling smooth.")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    // MARK: - Styling Helpers

    private func backgroundColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .added: return diffPalette.addedBackground
        case .removed: return diffPalette.removedBackground
        case .context: return Color.clear
        }
    }

    private func stripeColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .added: return diffPalette.addedAccent
        case .removed: return diffPalette.removedAccent
        case .context: return Color.clear
        }
    }

    private func markerSymbol(for kind: DiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        }
    }

    private func markerColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .added: return diffPalette.addedAccent
        case .removed: return diffPalette.removedAccent
        case .context: return colors.mutedText.swiftUIColor.opacity(0.45)
        }
    }

    private func formatByteCount(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.2f MiB", Double(bytes) / (1024 * 1024))
        }
        if bytes >= 1024 {
            return String(format: "%.1f KiB", Double(bytes) / 1024)
        }
        return "\(bytes) B"
    }

    private func formatSignedByteDelta(_ delta: Int) -> String {
        let sign = delta >= 0 ? "+" : "-"
        return "\(sign)\(formatByteCount(abs(delta)))"
    }

    private func recomputeIfNeeded() async {
        let key = diffTaskKey
        if computedInputKey == key, diffResult != nil {
            return
        }

        cursor = ChangeCursor()
        guard let computed = try? await DocumentDiffResult.computeDiff(
            prior: priorText, current: currentText, format: format, limits: limits
        ), !Task.isCancelled else { return }
        diffResult = computed
        computedInputKey = key
    }
}

extension DocumentFormat {
    var changeJumpDestination: String { self == .html ? "Source" : "Reader" }
}

extension DocumentDiffResult {
    /// Stay in the view task so dismissal and input changes cancel the edit search.
    @concurrent
    static func computeDiff(
        prior: String, current: String, format: DocumentFormat, limits: DocumentDiffLimits
    ) async throws -> DocumentDiffResult {
        try DocumentDiffEngine.diff(
            prior: prior, current: current, format: format, limits: limits,
            checkCancellation: Task.checkCancellation
        )
    }

    func comparisonBanner(showReportSource: Bool) -> String? {
        let rendered = format == .html && summary.hasChanges && !showReportSource
        return rendered || !hunks.isEmpty ? fallbackMessage : nil
    }
}

// MARK: - Shared Diff Helpers

struct SplitDiffRow: Identifiable {
    let id: String
    let left: DiffLine?
    let right: DiffLine?

    static func build(from lines: [DiffLine], idPrefix: String) -> [SplitDiffRow] {
        var rows: [SplitDiffRow] = []
        var i = 0
        while i < lines.count {
            if lines[i].kind == .context {
                rows.append(SplitDiffRow(id: "\(idPrefix)-\(lines[i].id)", left: lines[i], right: lines[i]))
                i += 1
            } else {
                var removed: [DiffLine] = []
                var added: [DiffLine] = []
                while i < lines.count && lines[i].kind == .removed {
                    removed.append(lines[i])
                    i += 1
                }
                while i < lines.count && lines[i].kind == .added {
                    added.append(lines[i])
                    i += 1
                }
                let count = max(removed.count, added.count)
                for idx in 0..<count {
                    let left = idx < removed.count ? removed[idx] : nil
                    let right = idx < added.count ? added[idx] : nil
                    let rowID = "\(idPrefix)-\(left?.id ?? "nil")-\(right?.id ?? "nil")-\(idx)"
                    rows.append(SplitDiffRow(id: rowID, left: left, right: right))
                }
            }
        }
        return rows
    }
}

enum DiffInlineHighlightRenderer {
    static func attributedText(
        for line: DiffLine,
        addedHighlight: Color,
        removedHighlight: Color
    ) -> AttributedString {
        let display = line.displayText.isEmpty ? " " : line.displayText
        var attributed = AttributedString(display)
        guard !line.inlineHighlights.isEmpty, !line.displayText.isEmpty else {
            return attributed
        }

        let highlightColor: Color
        switch line.kind {
        case .added:
            highlightColor = addedHighlight
        case .removed:
            highlightColor = removedHighlight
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
}

// MARK: - Supporting Internal Types

/// SwiftUI reuses this key across redraws. Hash only small fields, then compare
/// exact source bytes if a different input pair has the same sizes and settings.
final class DiffInputKey: Hashable, Sendable {
    private let prior: String
    private let current: String
    let priorBytes: Int
    let currentBytes: Int
    private let format: DocumentFormat
    private let limits: DocumentDiffLimits

    init(prior: String, current: String, format: DocumentFormat, limits: DocumentDiffLimits) {
        self.prior = prior
        self.current = current
        self.priorBytes = prior.utf8.count
        self.currentBytes = current.utf8.count
        self.format = format
        self.limits = limits
    }

    static func == (lhs: DiffInputKey, rhs: DiffInputKey) -> Bool {
        lhs === rhs || (lhs.format == rhs.format && lhs.limits == rhs.limits
            && lhs.priorBytes == rhs.priorBytes && lhs.currentBytes == rhs.currentBytes
            && SourceTextCodec.utf8BytesEqual(lhs.prior, rhs.prior)
            && SourceTextCodec.utf8BytesEqual(lhs.current, rhs.current))
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(format)
        hasher.combine(limits)
        hasher.combine(priorBytes)
        hasher.combine(currentBytes)
    }
}

private struct AdaptiveDiffPalette {
    let addedBackground: Color
    let addedInlineHighlight: Color
    let addedAccent: Color
    let removedBackground: Color
    let removedInlineHighlight: Color
    let removedAccent: Color

    init(isDark: Bool) {
        if isDark {
            self.addedBackground = Color(.sRGB, red: 0.12, green: 0.54, blue: 0.30, opacity: 0.20)
            self.addedInlineHighlight = Color(.sRGB, red: 0.18, green: 0.72, blue: 0.42, opacity: 0.36)
            self.addedAccent = Color(.sRGB, red: 0.36, green: 0.86, blue: 0.56, opacity: 1.0)
            self.removedBackground = Color(.sRGB, red: 0.82, green: 0.22, blue: 0.26, opacity: 0.22)
            self.removedInlineHighlight = Color(.sRGB, red: 0.92, green: 0.30, blue: 0.34, opacity: 0.38)
            self.removedAccent = Color(.sRGB, red: 0.98, green: 0.50, blue: 0.52, opacity: 1.0)
        } else {
            self.addedBackground = Color(.sRGB, red: 0.10, green: 0.56, blue: 0.28, opacity: 0.11)
            self.addedInlineHighlight = Color(.sRGB, red: 0.10, green: 0.62, blue: 0.30, opacity: 0.25)
            self.addedAccent = Color(.sRGB, red: 0.08, green: 0.48, blue: 0.24, opacity: 1.0)
            self.removedBackground = Color(.sRGB, red: 0.78, green: 0.16, blue: 0.20, opacity: 0.10)
            self.removedInlineHighlight = Color(.sRGB, red: 0.82, green: 0.18, blue: 0.22, opacity: 0.23)
            self.removedAccent = Color(.sRGB, red: 0.72, green: 0.14, blue: 0.18, opacity: 1.0)
        }
    }
}
