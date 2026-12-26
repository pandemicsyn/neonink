import CoreGraphics
import NeonInkCore

// MARK: - Responsive Workspace Layout

/// Pure layout calculations for the reader toolbar and inspector rail across wide and narrow windows.
enum ReaderWorkspaceLayout {
    static let compactToolbarThreshold: CGFloat = 660
    static let reviewInspectorIdealWidth: CGFloat = 330
    static let reviewInspectorMinWidth: CGFloat = 296
    static let standardInspectorIdealWidth: CGFloat = 284
    static let standardInspectorMinWidth: CGFloat = 264
    static let minimumReaderBodyWidth: CGFloat = 220

    static func isCompactToolbar(containerWidth: CGFloat) -> Bool {
        guard containerWidth > 0 else { return false }
        return containerWidth < compactToolbarThreshold
    }

    static func inspectorWidth(isReviewTab: Bool, containerWidth: CGFloat) -> CGFloat {
        let ideal = isReviewTab ? reviewInspectorIdealWidth : standardInspectorIdealWidth
        let minimum = isReviewTab ? reviewInspectorMinWidth : standardInspectorMinWidth
        guard containerWidth > 0 else {
            return ideal
        }
        let maxForReader = containerWidth - minimumReaderBodyWidth
        return min(ideal, max(minimum, maxForReader))
    }
}

// MARK: - Workspace Capabilities & Visibility Policy

/// Pure UI capability projection for coordinating Reader, Editor, and Review affordances
/// without duplicating controls, enabling editing on HTML, or auto-sharing feedback.
struct ReaderWorkspaceCapabilities: Equatable, Sendable {
    let hasDocument: Bool
    let documentFormat: DocumentFormat?
    let isEditing: Bool
    let canBeginEditing: Bool
    let canReturnToReaderState: Bool
    let hasRecoverableDraft: Bool
    let isDistractionFree: Bool
    let showInspector: Bool
    let isReviewTabSelected: Bool
    let hasActionableSelection: Bool
    let hasActiveReviewSelection: Bool
    var hasEditorConflict = false

    var isHTMLDocument: Bool {
        documentFormat == .html
    }

    /// True only when an open non-HTML document can transition into the Markdown source editor.
    var canStartEditing: Bool {
        hasDocument && !isHTMLDocument && !isEditing && canBeginEditing
    }

    /// True when the active Markdown editor should be rendered instead of the reader surface.
    var shouldDisplayEditorPane: Bool {
        isEditing && !isHTMLDocument
    }

    var canReturnToReader: Bool {
        shouldDisplayEditorPane && canReturnToReaderState
    }

    /// Quiet recovery banner shown in Reader mode when a Markdown document has a recoverable draft.
    var showsRecoverableDraftCue: Bool {
        hasDocument && !isHTMLDocument && !isEditing && hasRecoverableDraft
    }

    var isReviewInspectorVisible: Bool {
        hasDocument && showInspector && !isDistractionFree && isReviewTabSelected
    }

    /// Quiet bottom capture strip shown on reader selection unless Review already displays that selection.
    var showsPassageCaptureBar: Bool {
        hasDocument
            && !shouldDisplayEditorPane
            && hasActionableSelection
            && !(isReviewInspectorVisible && hasActiveReviewSelection)
    }

    var canFindInDocument: Bool {
        hasDocument && !hasEditorConflict
    }
}

// MARK: - Review Inspector Summary Projection

/// Compact counts derived from `ReviewInspectorState` for inspector tab badges and toolbar cues.
struct ReaderWorkspaceReviewSummary: Equatable, Sendable {
    let itemCount: Int
    let needsAttentionCount: Int

    static let empty = ReaderWorkspaceReviewSummary(
        itemCount: 0,
        needsAttentionCount: 0
    )

    init(itemCount: Int, needsAttentionCount: Int) {
        self.itemCount = max(0, itemCount)
        self.needsAttentionCount = max(0, needsAttentionCount)
    }

    init(state: ReviewInspectorState) {
        guard let document = state.document else {
            self = .empty
            return
        }
        self.init(
            itemCount: document.items.count,
            needsAttentionCount: document.needsReattachmentCount
        )
    }

    var hasAttentionNeeded: Bool {
        needsAttentionCount > 0
    }
}

// MARK: - Calm, Accessible Workspace Copy

enum ReaderWorkspaceCopy {
    static let recoverableDraftTitle = "You have unsaved changes"
    static let recoverableDraftDetail = "Open the editor to restore or discard your earlier edits."
    static let recoverableDraftActionTitle = "Review Changes"

    static let draftFlushFailedQuitMessage =
        "Couldn’t save a copy of your latest changes before quitting. Your edits are still open so you can save or copy them."
    static let draftFlushFailedWindowCloseMessage =
        "Couldn’t save a copy of your latest changes when closing the window. Your edits are still open so you can save or copy them."

    static func documentModeHelp(capabilities: ReaderWorkspaceCapabilities) -> String {
        if capabilities.isHTMLDocument {
            return "HTML files are read-only"
        }
        if capabilities.hasEditorConflict { return "Compare your changes with the saved document in Source." }
        if capabilities.canStartEditing && capabilities.hasRecoverableDraft {
            return "You have unsaved changes. Choose Live or Source to review them."
        }
        if capabilities.canStartEditing || capabilities.shouldDisplayEditorPane {
            return "Read the saved document, edit with Live Preview, or edit the Markdown source."
        }
        return "Editing is unavailable for the current document"
    }

    static func reviewButtonHelp(isActive: Bool, summary: ReaderWorkspaceReviewSummary) -> String {
        let base = isActive ? "Hide Review" : "Show Review (⌥⌘R)"
        if summary.needsAttentionCount > 0 {
            let suffix = summary.needsAttentionCount == 1
                ? "1 passage needs attention"
                : "\(summary.needsAttentionCount) passages need attention"
            return "\(base) · \(suffix)"
        }
        return base
    }

    static func reviewAccessibilityLabel(summary: ReaderWorkspaceReviewSummary) -> String {
        var parts = ["Review, \(summary.itemCount)"]
        if summary.needsAttentionCount > 0 {
            parts.append(
                summary.needsAttentionCount == 1
                    ? "1 needs attention"
                    : "\(summary.needsAttentionCount) need attention"
            )
        }
        return parts.joined(separator: ", ")
    }

    static func boundedSelectionPreview(_ raw: String, maxCharacters: Int = 110) -> String {
        let bounded = ReviewInspectorPresentation.boundedQuote(raw, maxCharacters: maxCharacters)
        return bounded.isEmpty ? "Selected passage" : bounded
    }
}
