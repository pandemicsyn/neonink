import Foundation
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct ReviewVersionHeaderSection: View {
    let document: ReviewDocumentContext
    let compact: Bool
    @State private var expanded = false
    let operations: ReviewInspectorOperationState
    let pendingVersionOperationID: UUID?
    let pendingAction: ReviewVersionActionKind?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    var compareLastRead: (() -> Void)?
    let onCompare: () -> Void
    let onSelectBaseline: (ReviewBaselineOption) -> Void
    let onAdvanceBaseline: () -> Void
    let onApprove: () -> Void
    let onRevokeApproval: () -> Void
    let onMarkRead: () -> Void
    let onMarkInboxReviewed: () -> Void
    let onReopenInboxReview: () -> Void

    private var isVersionBusy: Bool {
        operations.isInFlight(pendingVersionOperationID)
    }

    private var isApproving: Bool { isVersionBusy && pendingAction == .approve }

    private var canApprove: Bool {
        ReviewInspectorPresentation.canApproveCurrentRevision(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var canRevoke: Bool {
        ReviewInspectorPresentation.canRevokeApproval(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var canCompare: Bool {
        ReviewInspectorPresentation.canCompareWithBaseline(document: document)
    }

    private var canAdvanceBaseline: Bool {
        ReviewInspectorPresentation.canAdvanceBaselineToCurrent(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var hasBaselineMenuChoices: Bool {
        ReviewInspectorPresentation.hasBaselineMenuChoices(
            document: document, canAdvanceBaseline: canAdvanceBaseline, canCompareLastRead: compareLastRead != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if compact {
                DisclosureGroup("Revision \(document.version.currentRevision.displayLabel) · \(approvalTitle)", isExpanded: $expanded) {
                    versionDetails
                }
                .font(.callout)
            } else { versionDetails }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor.opacity(0.45))
    }

    private var versionDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            if document.version.showsReadingOrInboxRow { readingAndInboxRow }
            baselineAndCompareRow
            Divider()
            Text("\(document.fileName) · \(document.version.currentRevision.displayLabel)")
                .font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
            if !document.location.isEmpty {
                Text(document.location).font(.caption).lineLimit(2).foregroundStyle(colors.mutedText.swiftUIColor)
            }
            approvalRow
        }
    }

    private var approvalRow: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: approvalSymbolName)
                    .font(.subheadline)
                    .foregroundStyle(approvalTint)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(approvalTitle)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(approvalTitleColor)

                    if let subtitle = approvalSubtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(
                                document.version.approval.isInvalidated
                                    ? palette.warning
                                    : colors.mutedText.swiftUIColor
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 6)

            if case .approved = document.version.approval {
                if canRevoke || (isVersionBusy && pendingAction == .revoke) {
                    Button {
                        onRevokeApproval()
                    } label: {
                        Text(isVersionBusy && pendingAction == .revoke ? "Revoking…" : "Revoke")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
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
                    .disabled(isVersionBusy)
                    .help("Revoke your approval for revision \(document.version.currentRevision.displayLabel)")
                    .accessibilityLabel("Revoke approval for \(document.fileName), \(document.location), revision \(document.version.currentRevision.displayLabel)")
                    .accessibilityHint("Removes approval for this version. Comments stay in place.")
                }
            } else {
                Button {
                    onApprove()
                } label: {
                    HStack(spacing: 4) {
                        if isApproving {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(isApproving ? "Approving…" : "Approve")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(
                        canApprove
                            ? palette.accentForeground
                            : colors.mutedText.swiftUIColor.opacity(0.55)
                    )
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                canApprove
                                    ? colors.accent.swiftUIColor
                                    : colors.windowBackground.swiftUIColor
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(
                                canApprove ? Color.clear : colors.border.swiftUIColor,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!canApprove)
                .help(
                    ReviewInspectorPresentation.approvalHelpText(
                        document: document,
                        operations: operations,
                        pendingVersionOperationID: pendingVersionOperationID
                    )
                )
                .accessibilityLabel("Approve \(document.fileName), \(document.location), revision \(document.version.currentRevision.displayLabel)")
                .accessibilityHint("Approves only this version. A later edit needs new approval.")
            }
        }
    }

    @ViewBuilder
    private var baselineAndCompareRow: some View {
        if let baseline = document.version.baseline, baseline.revision.revision == document.version.currentRevision.revision {
            Label("Same text as the review version", systemImage: "equal.circle").font(.callout)
            if baseline.revertedToBaselineContent {
                Text("The text matches a previous revision. This revision has its own approval status.")
                    .font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            baselinePickerMenu
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        baselinePickerMenu
                        Spacer(minLength: 6)
                        compareButton
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        baselinePickerMenu
                        compareButton
                    }
                }

                if let detail = baselineStatusCaption {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(
                            document.version.baseline?.hasChangesSinceBaseline == true
                                ? colors.text.swiftUIColor.opacity(0.82)
                                : colors.mutedText.swiftUIColor
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var compareButton: some View {
        Button {
            onCompare()
        } label: {
            Label("Compare with Review Version", systemImage: "doc.text.magnifyingglass")
                .font(.caption.weight(.medium))
                .foregroundStyle(
                    canCompare
                        ? colors.accent.swiftUIColor
                        : colors.mutedText.swiftUIColor.opacity(0.5)
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            canCompare
                                ? colors.accent.swiftUIColor.opacity(0.12)
                                : colors.windowBackground.swiftUIColor.opacity(0.6)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            canCompare
                                ? colors.accent.swiftUIColor.opacity(0.32)
                                : colors.border.swiftUIColor,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!canCompare)
        .help(ReviewInspectorPresentation.compareHelpText(document: document))
        .accessibilityLabel("Compare with Review Version")
    }

    @ViewBuilder
    private var baselinePickerMenu: some View {
        let labelTitle: String = {
            if let baseline = document.version.baseline, baseline.revision.revision != document.version.currentRevision.revision {
                return "\(baseline.label) · \(baseline.revision.displayLabel)"
            }
            return "Comparison options"
        }()

        if hasBaselineMenuChoices {
            Menu {
                if let compareLastRead { Button("Compare with Last Read Version", action: compareLastRead) }
                ForEach(document.version.baselineOptions) { option in
                    let enabled = ReviewInspectorPresentation.canSelectBaselineOption(
                        option,
                        document: document,
                        operations: operations,
                        pendingVersionOperationID: pendingVersionOperationID
                    )
                    Button {
                        onSelectBaseline(option)
                    } label: {
                        if option.isSelected {
                            Label("\(option.title) (\(option.revision.displayLabel))", systemImage: "checkmark")
                        } else {
                            Text("\(option.title) (\(option.revision.displayLabel))")
                        }
                    }
                    .disabled(!enabled)
                }

                if !document.version.baselineOptions.isEmpty && canAdvanceBaseline {
                    Divider()
                }

                if canAdvanceBaseline {
                    Button("Use Current Version (\(document.version.currentRevision.displayLabel)) for Future Comparisons") {
                        onAdvanceBaseline()
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)
                    Text(labelTitle)
                        .font(.caption)
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 7)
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
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(isVersionBusy || !document.availability.isAvailable)
            .help("Comparison options")
            .accessibilityLabel("Comparison version: \(labelTitle)")
            .accessibilityHint("Show comparison options")
        } else {
            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text(labelTitle)
                    .font(.caption)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
            }
            .accessibilityLabel("Comparison version: \(labelTitle)")
        }
    }

    private var readingAndInboxRow: some View {
        let canMarkRead = ReviewInspectorPresentation.canMarkRead(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
        let canMarkReviewed = ReviewInspectorPresentation.canMarkInboxReviewed(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
        let canReopenReview = ReviewInspectorPresentation.canReopenInboxReview(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )

        let statusText = Text(readingAndInboxSummaryText)
            .font(.caption2)
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)

        let actionButtons = HStack(spacing: 8) {
            if canMarkRead {
                Button("Mark Read", action: onMarkRead)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(colors.link.swiftUIColor)
                    .help("Mark this revision read without marking it reviewed or approved")
                    .accessibilityHint("Marks the current revision as read without changing inbox review or approval")
            }

            if canMarkReviewed {
                Button("Mark Reviewed", action: onMarkInboxReviewed)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(colors.link.swiftUIColor)
                    .help("Clear this revision from the review inbox without approving it")
                    .accessibilityHint("Marks the current revision reviewed in your inbox without approving it")
            } else if canReopenReview {
                Button("Reopen Review", action: onReopenInboxReview)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .help("Return this revision to your review inbox")
                    .accessibilityHint("Returns the current revision to your review inbox")
            }
        }
        .fixedSize()

        return VStack(alignment: .leading, spacing: 6) {
            Rectangle()
                .fill(colors.border.swiftUIColor.opacity(0.45))
                .frame(height: 1)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    statusText
                    Spacer(minLength: 4)
                    actionButtons
                }

                VStack(alignment: .leading, spacing: 5) {
                    statusText
                    actionButtons
                }
            }
        }
    }

    private var approvalSymbolName: String {
        switch document.version.approval {
        case .approved:
            return "checkmark.seal.fill"
        case .notApproved:
            return "circle"
        case .invalidatedByChange, .staleRevision:
            return "exclamationmark.triangle.fill"
        case .unavailable:
            return "exclamationmark.circle"
        }
    }

    private var approvalTint: Color {
        switch document.version.approval {
        case .approved:
            return palette.approved
        case .notApproved, .unavailable:
            return colors.mutedText.swiftUIColor
        case .invalidatedByChange, .staleRevision:
            return palette.warning
        }
    }

    private var approvalTitle: String {
        switch document.version.approval {
        case .approved:
            return "Approved"
        case .notApproved:
            return "Not approved"
        case .invalidatedByChange:
            return "Changed since approval"
        case .staleRevision:
            return "Revision outdated"
        case .unavailable:
            return "Approval unavailable"
        }
    }

    private var approvalTitleColor: Color {
        switch document.version.approval {
        case .approved:
            return palette.approved
        case .invalidatedByChange, .staleRevision:
            return palette.warning
        case .notApproved, .unavailable:
            return colors.text.swiftUIColor
        }
    }

    private var approvalSubtitle: String? {
        switch document.version.approval {
        case .approved(let rev, let approvedAtLabel, _):
            if let approvedAtLabel, !approvedAtLabel.isEmpty {
                return "Rev \(rev.displayLabel) · \(approvedAtLabel)"
            }
            return "Exact rev \(rev.displayLabel)"
        case .notApproved:
            return "Approval applies only to version \(document.version.currentRevision.displayLabel)."
        case .invalidatedByChange(let previousRev, let approvedAtLabel, let detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            let suffix = approvedAtLabel.map { " (\($0))" } ?? ""
            return "Previously approved version \(previousRev)\(suffix)"
        case .staleRevision(let detail):
            return detail
        case .unavailable(let reason):
            return reason
        }
    }

    private var baselineStatusCaption: String? {
        guard let baseline = document.version.baseline else {
            return nil
        }
        if !baseline.canCompare, let reason = baseline.comparisonUnavailableReason, !reason.isEmpty {
            return reason
        }
        if baseline.revertedToBaselineContent {
            return "Matches \(baseline.revision.displayLabel) text in a newer revision"
        }
        if baseline.hasChangesSinceBaseline {
            return "Changed since \(baseline.revision.displayLabel)"
        }
        if let captured = baseline.capturedAtLabel, !captured.isEmpty {
            return "Matches review version · \(captured)"
        }
        return "Matches review version"
    }

    private var readingAndInboxSummaryText: String {
        var parts: [String] = []
        switch document.version.readingStatus {
        case .unread: parts.append("Unread")
        case .read: parts.append("Read")
        case .untracked: break
        }
        switch document.version.inboxReviewStatus {
        case .pendingReview: parts.append("Inbox: Needs review")
        case .reviewed: parts.append("Inbox: Reviewed")
        case .untracked: break
        }
        return parts.joined(separator: " · ")
    }
}
