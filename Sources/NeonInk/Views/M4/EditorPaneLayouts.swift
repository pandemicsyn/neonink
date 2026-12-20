import SwiftUI

// MARK: - Responsive Layout Policy & Custom SwiftUI Layouts

enum EditorPaneToolbarLayout: Equatable, Sendable {
    case wide
    case compactTwoRow
    case ultraCompactStacked
}

enum EditorPaneBannerLayout: Equatable, Sendable {
    case inline
    case stacked
}

/// Pure responsive layout calculations for `EditorPane` header, banner, and title chrome.
enum EditorPaneLayout {
    static let toolbarHorizontalPadding: CGFloat = 12
    static let wideToolbarThreshold: CGFloat = 660
    static let ultraCompactToolbarThreshold: CGFloat = 290
    static let minimumWideIdentityWidth: CGFloat = 220

    static let bannerHorizontalPadding: CGFloat = 14
    static let inlineRecoveryBannerThreshold: CGFloat = 620
    static let minimumInlineRecoveryCopyWidth: CGFloat = 240

    static let minimumInlineTitleWidth: CGFloat = 72

    static func toolbarLayout(for containerWidth: CGFloat) -> EditorPaneToolbarLayout {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return .wide
        }
        if containerWidth >= wideToolbarThreshold {
            return .wide
        }
        if containerWidth >= ultraCompactToolbarThreshold {
            return .compactTwoRow
        }
        return .ultraCompactStacked
    }

    static func recoveryBannerLayout(for containerWidth: CGFloat) -> EditorPaneBannerLayout {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return .inline
        }
        return containerWidth >= inlineRecoveryBannerThreshold ? .inline : .stacked
    }

    static func shouldKeepTitleAndPillInline(
        availableWidth: CGFloat,
        pillWidth: CGFloat,
        spacing: CGFloat = 6,
        minTitleWidth: CGFloat = minimumInlineTitleWidth
    ) -> Bool {
        guard availableWidth.isFinite, availableWidth > 0 else {
            return true
        }
        return availableWidth >= pillWidth + spacing + minTitleWidth
    }
}

/// Arranges `[identity, formatting, divider, actions]` in a single row on wide widths,
/// two balanced rows at compact widths (290–659pt), or three stacked rows below 290pt
/// without duplicating controls or triggering `@State` geometry feedback loops.
struct EditorToolbarLayout: Layout {
    let horizontalPadding: CGFloat
    let wideSpacing: CGFloat = 10
    let compactHorizontalSpacing: CGFloat = 10
    let rowSpacing: CGFloat = 7
    let stackedRowSpacing: CGFloat = 6
    let dividerWidth: CGFloat = 1
    let dividerHeight: CGFloat = 16

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard subviews.count == 4 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }

        let identity = subviews[0]
        let formatting = subviews[1]
        let actions = subviews[3]

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let identitySize = identity.sizeThatFits(.unspecified)
            let formattingSize = formatting.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            let totalWidth = identitySize.width
                + wideSpacing
                + formattingSize.width
                + wideSpacing
                + dividerWidth
                + wideSpacing
                + actionsSize.width
            return CGSize(
                width: totalWidth,
                height: max(identitySize.height, formattingSize.height, actionsSize.height)
            )
        }

        let width = max(0, proposedWidth)
        switch resolvedMode(for: width, subviews: subviews) {
        case .wide(let formattingSize, let actionsSize, let identityWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: identityWidth, height: nil))
            return CGSize(
                width: width,
                height: max(identitySize.height, formattingSize.height, actionsSize.height)
            )

        case .compactTwoRow(let formattingSize, let actionsSize, _):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let row2Height = max(formattingSize.height, actionsSize.height)
            return CGSize(
                width: width,
                height: identitySize.height + rowSpacing + row2Height
            )

        case .ultraCompactStacked:
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let formattingSize = formatting.sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(
                width: width,
                height: identitySize.height + stackedRowSpacing + actionsSize.height + stackedRowSpacing + formattingSize.height
            )
        }
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 4 else {
            for subview in subviews {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
            }
            return
        }

        let identity = subviews[0]
        let formatting = subviews[1]
        let divider = subviews[2]
        let actions = subviews[3]
        let width = max(0, bounds.width)

        switch resolvedMode(for: width, subviews: subviews) {
        case .wide(let formattingSize, let actionsSize, let identityWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: identityWidth, height: nil))
            let midY = bounds.midY

            identity.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: identityWidth, height: identitySize.height)
            )

            actions.place(
                at: CGPoint(x: bounds.maxX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsSize)
            )

            let dividerTrailingX = bounds.maxX - actionsSize.width - wideSpacing
            divider.place(
                at: CGPoint(x: dividerTrailingX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(width: dividerWidth, height: dividerHeight)
            )

            let formattingTrailingX = dividerTrailingX - dividerWidth - wideSpacing
            formatting.place(
                at: CGPoint(x: formattingTrailingX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(formattingSize)
            )

        case .compactTwoRow(let formattingSize, let actionsSize, let formattingAvailableWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let row2Height = max(formattingSize.height, actionsSize.height)
            let row2MidY = bounds.minY + identitySize.height + rowSpacing + row2Height / 2

            identity.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: identitySize.height)
            )

            divider.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: 0, height: 0)
            )

            formatting.place(
                at: CGPoint(x: bounds.minX, y: row2MidY),
                anchor: .leading,
                proposal: ProposedViewSize(width: formattingAvailableWidth, height: formattingSize.height)
            )

            actions.place(
                at: CGPoint(x: bounds.maxX, y: row2MidY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsSize)
            )

        case .ultraCompactStacked:
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let formattingSize = formatting.sizeThatFits(ProposedViewSize(width: width, height: nil))

            var cursorY = bounds.minY
            identity.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: identitySize.height)
            )

            cursorY += identitySize.height + stackedRowSpacing
            actions.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: actionsSize.height)
            )

            cursorY += actionsSize.height + stackedRowSpacing
            formatting.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: formattingSize.height)
            )

            divider.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: 0, height: 0)
            )
        }
    }

    private enum ResolvedMode {
        case wide(formattingSize: CGSize, actionsSize: CGSize, identityWidth: CGFloat)
        case compactTwoRow(formattingSize: CGSize, actionsSize: CGSize, formattingAvailableWidth: CGFloat)
        case ultraCompactStacked
    }

    private func resolvedMode(for width: CGFloat, subviews: Subviews) -> ResolvedMode {
        let formatting = subviews[1]
        let actions = subviews[3]
        let containerWidth = width + horizontalPadding * 2
        let baseMode = EditorPaneLayout.toolbarLayout(for: containerWidth)

        if baseMode == .wide {
            let formattingSize = formatting.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            let rightClusterWidth = formattingSize.width
                + wideSpacing
                + dividerWidth
                + wideSpacing
                + actionsSize.width
            let identityWidth = width - rightClusterWidth - wideSpacing
            if identityWidth >= EditorPaneLayout.minimumWideIdentityWidth {
                return .wide(
                    formattingSize: formattingSize,
                    actionsSize: actionsSize,
                    identityWidth: identityWidth
                )
            }
        }

        if baseMode != .ultraCompactStacked {
            let actionsSize = actions.sizeThatFits(.unspecified)
            let formattingAvailableWidth = max(0, width - actionsSize.width - compactHorizontalSpacing)
            let formattingSize = formatting.sizeThatFits(
                ProposedViewSize(width: formattingAvailableWidth, height: nil)
            )
            if formattingSize.width + compactHorizontalSpacing + actionsSize.width <= width + 0.5 {
                return .compactTwoRow(
                    formattingSize: formattingSize,
                    actionsSize: actionsSize,
                    formattingAvailableWidth: formattingAvailableWidth
                )
            }
        }

        return .ultraCompactStacked
    }
}

/// Keeps the document title and status pill side-by-side with tail truncation on the title
/// while guaranteeing the status pill never wraps internally, stacking only at extreme widths.
struct AdaptiveTitleAndPillLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat
    let minInlineTitleWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }

        let title = subviews[0]
        let pill = subviews[1]
        let pillSize = pill.sizeThatFits(.unspecified)

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let titleSize = title.sizeThatFits(.unspecified)
            return CGSize(
                width: titleSize.width + horizontalSpacing + pillSize.width,
                height: max(titleSize.height, pillSize.height)
            )
        }

        let width = max(0, proposedWidth)
        if EditorPaneLayout.shouldKeepTitleAndPillInline(
            availableWidth: width,
            pillWidth: pillSize.width,
            spacing: horizontalSpacing,
            minTitleWidth: minInlineTitleWidth
        ) {
            let maxTitleWidth = max(0, width - pillSize.width - horizontalSpacing)
            let titleSize = title.sizeThatFits(ProposedViewSize(width: maxTitleWidth, height: nil))
            let clampedTitleWidth = min(titleSize.width, maxTitleWidth)
            return CGSize(
                width: min(width, clampedTitleWidth + horizontalSpacing + pillSize.width),
                height: max(titleSize.height, pillSize.height)
            )
        }

        let titleSize = title.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(
            width: width,
            height: titleSize.height + verticalSpacing + pillSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 2 else {
            for subview in subviews {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
            }
            return
        }

        let title = subviews[0]
        let pill = subviews[1]
        let pillSize = pill.sizeThatFits(.unspecified)
        let width = max(0, bounds.width)

        if EditorPaneLayout.shouldKeepTitleAndPillInline(
            availableWidth: width,
            pillWidth: pillSize.width,
            spacing: horizontalSpacing,
            minTitleWidth: minInlineTitleWidth
        ) {
            let maxTitleWidth = max(0, width - pillSize.width - horizontalSpacing)
            let titleSize = title.sizeThatFits(ProposedViewSize(width: maxTitleWidth, height: nil))
            let clampedTitleWidth = min(titleSize.width, maxTitleWidth)
            let midY = bounds.midY

            title.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: clampedTitleWidth, height: titleSize.height)
            )
            pill.place(
                at: CGPoint(x: bounds.minX + clampedTitleWidth + horizontalSpacing, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(pillSize)
            )
        } else {
            let titleSize = title.sizeThatFits(ProposedViewSize(width: width, height: nil))
            title.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: titleSize.height)
            )
            pill.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + titleSize.height + verticalSpacing),
                anchor: .topLeading,
                proposal: ProposedViewSize(pillSize)
            )
        }
    }
}

/// Arranges a small cluster of action controls horizontally when they fit cleanly,
/// falling back to a leading-aligned vertical stack on very narrow widths so labels never truncate.
struct AdaptiveActionRowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = inlineTotalWidth(for: idealSizes)
        let inlineHeight = idealSizes.map(\.height).max() ?? 0

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            return CGSize(width: inlineWidth, height: inlineHeight)
        }

        let width = max(0, proposedWidth)
        if inlineWidth <= width + 0.5 {
            return CGSize(width: inlineWidth, height: inlineHeight)
        }

        let stackedHeight = idealSizes.reduce(CGFloat(0)) { $0 + $1.height }
            + verticalSpacing * CGFloat(max(0, idealSizes.count - 1))
        let maxItemWidth = idealSizes.map(\.width).max() ?? 0
        return CGSize(width: min(width, maxItemWidth), height: stackedHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = inlineTotalWidth(for: idealSizes)
        let width = max(0, bounds.width)

        if inlineWidth <= width + 0.5 {
            var cursorX = bounds.minX
            let midY = bounds.midY
            for (index, subview) in subviews.enumerated() {
                let size = idealSizes[index]
                subview.place(
                    at: CGPoint(x: cursorX, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(size)
                )
                cursorX += size.width + horizontalSpacing
            }
        } else {
            var cursorY = bounds.minY
            for (index, subview) in subviews.enumerated() {
                let size = idealSizes[index]
                let clampedWidth = min(size.width, width)
                subview.place(
                    at: CGPoint(x: bounds.minX, y: cursorY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: clampedWidth, height: size.height)
                )
                cursorY += size.height + verticalSpacing
            }
        }
    }

    private func inlineTotalWidth(for sizes: [CGSize]) -> CGFloat {
        let sum = sizes.reduce(CGFloat(0)) { $0 + $1.width }
        return sum + horizontalSpacing * CGFloat(max(0, sizes.count - 1))
    }
}

/// Arranges the draft recovery banner's copy and action buttons side-by-side on wide surfaces
/// and in a clean two-row stack on compact widths so summary, timestamp, and actions stay readable.
struct AdaptiveRecoveryBannerLayout: Layout {
    let horizontalPadding: CGFloat
    let inlineSpacing: CGFloat = 12
    let stackedSpacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let copy = subviews.first else { return .zero }
        guard subviews.count >= 2 else {
            return copy.sizeThatFits(proposal)
        }

        let actions = subviews[1]

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let copySize = copy.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            return CGSize(
                width: copySize.width + inlineSpacing + actionsSize.width,
                height: max(copySize.height, actionsSize.height)
            )
        }

        let width = max(0, proposedWidth)
        let actionsInlineSize = actions.sizeThatFits(.unspecified)
        if shouldUseInline(for: width, actionsInlineWidth: actionsInlineSize.width) {
            let copyWidth = max(0, width - actionsInlineSize.width - inlineSpacing)
            let copySize = copy.sizeThatFits(ProposedViewSize(width: copyWidth, height: nil))
            return CGSize(
                width: width,
                height: max(copySize.height, actionsInlineSize.height)
            )
        }

        let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(
            width: width,
            height: copySize.height + stackedSpacing + actionsSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let copy = subviews.first else { return }
        let width = max(0, bounds.width)

        guard subviews.count >= 2 else {
            let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
            copy.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: copySize.height)
            )
            return
        }

        let actions = subviews[1]
        let actionsInlineSize = actions.sizeThatFits(.unspecified)

        if shouldUseInline(for: width, actionsInlineWidth: actionsInlineSize.width) {
            let copyWidth = max(0, width - actionsInlineSize.width - inlineSpacing)
            let copySize = copy.sizeThatFits(ProposedViewSize(width: copyWidth, height: nil))
            let midY = bounds.midY

            copy.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: copyWidth, height: copySize.height)
            )
            actions.place(
                at: CGPoint(x: bounds.maxX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsInlineSize)
            )
        } else {
            let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))

            copy.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: copySize.height)
            )
            actions.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + copySize.height + stackedSpacing),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: actionsSize.height)
            )
        }
    }

    private func shouldUseInline(for width: CGFloat, actionsInlineWidth: CGFloat) -> Bool {
        let containerWidth = width + horizontalPadding * 2
        guard EditorPaneLayout.recoveryBannerLayout(for: containerWidth) == .inline else {
            return false
        }
        let remainingForCopy = width - actionsInlineWidth - inlineSpacing
        return remainingForCopy >= EditorPaneLayout.minimumInlineRecoveryCopyWidth
    }
}
