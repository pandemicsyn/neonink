import SwiftUI

// MARK: - Responsive Layout Policy & Custom SwiftUI Layouts

enum EditorPaneBannerLayout: Equatable, Sendable {
    case inline
    case stacked
}

/// The draft banner must continue to fit beside the inspector at narrow widths.
enum EditorPaneLayout {
    static let bannerHorizontalPadding: CGFloat = 14
    static let inlineRecoveryBannerThreshold: CGFloat = 620
    static let minimumInlineRecoveryCopyWidth: CGFloat = 240

    static func recoveryBannerLayout(for containerWidth: CGFloat) -> EditorPaneBannerLayout {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return .inline
        }
        return containerWidth >= inlineRecoveryBannerThreshold ? .inline : .stacked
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
