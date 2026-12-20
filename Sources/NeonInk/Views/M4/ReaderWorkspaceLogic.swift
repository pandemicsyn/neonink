import CoreGraphics
import Foundation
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
    let isStandardSaveEnabled: Bool
    let canReturnToReaderState: Bool
    let hasRecoverableDraft: Bool
    let isDistractionFree: Bool
    let showInspector: Bool
    let isReviewTabSelected: Bool
    let hasActionableSelection: Bool
    let hasActiveReviewSelection: Bool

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

    /// Mirrors `EditorPaneState.isStandardSaveEnabled` so menu `Cmd+S` never bypasses conflict review.
    var canSaveInEditor: Bool {
        shouldDisplayEditorPane && isStandardSaveEnabled
    }

    var canReturnToReader: Bool {
        shouldDisplayEditorPane && canReturnToReaderState
    }

    /// Reader-specific controls (Edit, Find, Source View, M2 Compare) stay hidden while `EditorPane` owns the toolbar.
    var showsReaderOnlyToolbarControls: Bool {
        !shouldDisplayEditorPane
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

    var canCapturePassageForReview: Bool {
        hasDocument && !shouldDisplayEditorPane && hasActionableSelection
    }

    var canFindInDocument: Bool {
        hasDocument && !shouldDisplayEditorPane
    }

    func canToggleSourceView(storeCanToggleSourceView: Bool) -> Bool {
        !shouldDisplayEditorPane && storeCanToggleSourceView
    }
}

// MARK: - Review Inspector Summary Projection

/// Compact counts derived from `ReviewInspectorState` for inspector tab badges and toolbar cues.
struct ReaderWorkspaceReviewSummary: Equatable, Sendable {
    let itemCount: Int
    let openSharedCount: Int
    let needsAttentionCount: Int

    static let empty = ReaderWorkspaceReviewSummary(
        itemCount: 0,
        openSharedCount: 0,
        needsAttentionCount: 0
    )

    init(itemCount: Int, openSharedCount: Int, needsAttentionCount: Int) {
        self.itemCount = max(0, itemCount)
        self.openSharedCount = max(0, openSharedCount)
        self.needsAttentionCount = max(0, needsAttentionCount)
    }

    init(state: ReviewInspectorState) {
        guard let document = state.document else {
            self = .empty
            return
        }
        self.init(
            itemCount: document.items.count,
            openSharedCount: document.openSharedThreadCount,
            needsAttentionCount: document.needsReattachmentCount
        )
    }

    var hasAttentionNeeded: Bool {
        needsAttentionCount > 0
    }
}

// MARK: - Calm, Accessible Workspace Copy

enum ReaderWorkspaceCopy {
    static let recoverableDraftTitle = "Unsaved draft available"
    static let recoverableDraftDetail = "Open the editor to recover or discard your earlier edits."
    static let recoverableDraftActionTitle = "Review Draft"

    static let draftFlushFailedQuitMessage =
        "Couldn’t save your latest draft before quitting. Your edits are still open so you can save or copy them."
    static let draftFlushFailedWindowCloseMessage =
        "Couldn’t save your latest draft when closing the window. Your edits are still open so you can save or copy them."

    static func editButtonHelp(capabilities: ReaderWorkspaceCapabilities) -> String {
        if capabilities.isHTMLDocument {
            return "HTML reports are read-only"
        }
        if capabilities.canStartEditing && capabilities.hasRecoverableDraft {
            return "Edit Markdown — Unsaved draft available (⌥⌘E)"
        }
        if capabilities.canStartEditing {
            return "Edit Markdown (⌥⌘E)"
        }
        return "Edit Markdown is unavailable for this document (⌥⌘E)"
    }

    static func editButtonAccessibilityLabel(capabilities: ReaderWorkspaceCapabilities) -> String {
        if capabilities.isHTMLDocument {
            return "Edit Markdown (Unavailable for HTML)"
        }
        if capabilities.canStartEditing && capabilities.hasRecoverableDraft {
            return "Edit Markdown, unsaved draft available"
        }
        return "Edit Markdown"
    }

    static func editButtonAccessibilityHint(capabilities: ReaderWorkspaceCapabilities) -> String {
        if capabilities.isHTMLDocument {
            return "HTML reports can be read and reviewed, but cannot be edited"
        }
        if capabilities.canStartEditing && capabilities.hasRecoverableDraft {
            return "Open the Markdown source editor to review or recover your saved draft"
        }
        if capabilities.canStartEditing {
            return "Switch to the Markdown source editor"
        }
        return "Editing is unavailable for the current document"
    }

    static func reviewButtonHelp(isActive: Bool, summary: ReaderWorkspaceReviewSummary) -> String {
        let base = isActive ? "Hide Review (⌥⌘R)" : "Show Review (⌥⌘R)"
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
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !collapsed.isEmpty else {
            return "Selected passage"
        }
        guard maxCharacters > 1, collapsed.count > maxCharacters else {
            return collapsed
        }

        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: maxCharacters - 1)
        let prefix = collapsed[..<endIndex].trimmingCharacters(in: .whitespaces)
        return "\(prefix)…"
    }

    static let passageCaptureHelp =
        "Capture this passage in Review as a private note or shared comment (⌥⌘N). Nothing is shared until you choose Share."
    static let passageCaptureAccessibilityHint =
        "Opens the Review inspector with this passage ready for a private note or optional shared comment"
}
