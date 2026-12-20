import CoreGraphics
import Foundation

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
