import AppKit
import Foundation
import NeonInkKit

public extension EditorSaveState {
    var statusLabel: String {
        switch self {
        case .clean:
            return "Saved"
        case .dirty:
            return "Unsaved changes"
        case .saving:
            return "Saving…"
        case .saved:
            return "Saved"
        case .failed:
            return "Save failed"
        case .conflict:
            return "Changed on disk"
        }
    }
}

// MARK: - Composable EditorPane State & Actions

/// Value-type presentation state supplied to `EditorPane` by an external controller.
public struct EditorPaneState: Equatable, Sendable {
    public var documentID: String
    public var documentTitle: String
    public var relativePath: String?
    public var isEditable: Bool
    public var savesAutomatically: Bool
    public var saveState: EditorSaveState
    public var canSave: Bool
    public var canReturnToReader: Bool
    public var draftRecovery: EditorDraftRecoveryState?
    public var conflict: EditorConflictState?
    public var lineEndingDisplayLabel: String?
    public var statusMessage: String?
    public var undoResetRevision: Int

    public init(
        documentID: String,
        documentTitle: String,
        relativePath: String? = nil,
        isEditable: Bool = true,
        savesAutomatically: Bool = false,
        saveState: EditorSaveState = .clean,
        canSave: Bool = false,
        canReturnToReader: Bool = true,
        draftRecovery: EditorDraftRecoveryState? = nil,
        conflict: EditorConflictState? = nil,
        lineEndingDisplayLabel: String? = nil,
        statusMessage: String? = nil,
        undoResetRevision: Int = 0
    ) {
        self.documentID = documentID
        self.documentTitle = documentTitle
        self.relativePath = relativePath
        self.isEditable = isEditable
        self.savesAutomatically = savesAutomatically
        self.saveState = saveState
        self.canSave = canSave
        self.canReturnToReader = canReturnToReader
        self.draftRecovery = draftRecovery
        self.conflict = conflict
        self.lineEndingDisplayLabel = lineEndingDisplayLabel
        self.statusMessage = statusMessage
        self.undoResetRevision = undoResetRevision
    }

    var statusBannerMessage: String? {
        guard let statusMessage, !statusMessage.isEmpty,
              statusMessage != conflict?.reason, statusMessage != draftRecovery?.summary else { return nil }
        return statusMessage
    }

    var autosaveStatus: (label: String, spoken: String, help: String) {
        if let failure = saveState.failureMessage {
            return (saveState.statusLabel, "Save failed", failure)
        }
        let saving = saveState.isSaving || saveState == .dirty
        return (saving ? "Saving…" : "Saved", saving ? "Saving changes" : "Changes saved",
                "Changes save automatically. Press ⌘S to save now.")
    }

    var visibleLineEnding: String? {
        guard let lineEndingDisplayLabel, !lineEndingDisplayLabel.isEmpty, lineEndingDisplayLabel != "LF" else { return nil }
        return lineEndingDisplayLabel
    }

    func spokenPosition(_ metrics: EditorCursorMetrics) -> String {
        "Line \(metrics.line), Column \(metrics.column)"
            + (metrics.selectedCharacterCount > 0 ? ", \(metrics.selectedCharacterCount) characters selected" : "")
            + (visibleLineEnding.map { ", \($0)" } ?? "")
    }

    /// True only when ordinary `Cmd+S` / toolbar Save is allowed (never unconditionally overwrites a conflict).
    public var isStandardSaveEnabled: Bool {
        canSave && !saveState.isSaving && conflict == nil
    }
}

/// Separate action callbacks supplied to `EditorPane` by an external controller.
@MainActor
public struct EditorPaneActions {
    public var onSave: () -> Void
    public var onReturnToReader: (_ sourceUTF16Offset: Int) -> Void
    public var onRecoverDraft: (() -> Void)?
    public var onDiscardDraft: (() -> Void)?
    public var onSaveAfterConflictReview: (() -> Void)?
    public var onUseDiskVersion: (() -> Void)?
    public var onDismissStatusMessage: (() -> Void)?

    public init(
        onSave: @escaping () -> Void = {},
        onReturnToReader: @escaping (_ sourceUTF16Offset: Int) -> Void = { _ in },
        onRecoverDraft: (() -> Void)? = nil,
        onDiscardDraft: (() -> Void)? = nil,
        onSaveAfterConflictReview: (() -> Void)? = nil,
        onUseDiskVersion: (() -> Void)? = nil,
        onDismissStatusMessage: (() -> Void)? = nil
    ) {
        self.onSave = onSave
        self.onReturnToReader = onReturnToReader
        self.onRecoverDraft = onRecoverDraft
        self.onDiscardDraft = onDiscardDraft
        self.onSaveAfterConflictReview = onSaveAfterConflictReview
        self.onUseDiskVersion = onUseDiskVersion
        self.onDismissStatusMessage = onDismissStatusMessage
    }
}

// MARK: - Markdown Shortcuts & Commands

/// Keyboard-friendly Markdown formatting commands supported by the source editor.
public enum EditorMarkdownCommand: Equatable, Hashable, Sendable {
    case bold
    case italic
    case inlineCode
    case link
    case heading(level: Int)
    case clearHeading

    public var undoActionName: String {
        switch self {
        case .bold:
            return "Bold"
        case .italic:
            return "Italic"
        case .inlineCode:
            return "Inline Code"
        case .link:
            return "Link"
        case .heading(let level):
            let clamped = min(max(1, level), 6)
            return "Heading \(clamped)"
        case .clearHeading:
            return "Plain Paragraph"
        }
    }

    public var shortcutDisplayLabel: String {
        switch self {
        case .bold:
            return "⌘B"
        case .italic:
            return "⌘I"
        case .inlineCode:
            return "⌘E"
        case .link:
            return "⇧⌘K"
        case .heading(let level):
            let clamped = min(max(1, level), 6)
            return "⌥⌘\(clamped)"
        case .clearHeading:
            return "⌥⌘0"
        }
    }
}

/// High-level keyboard action dispatched by `MarkdownSourceTextView.performKeyEquivalent(with:)`.
public enum EditorKeyAction: Equatable, Hashable, Sendable {
    case save
    case returnToReader
    case format(EditorMarkdownCommand)
}

/// Deterministic key-equivalent matcher shared by AppKit event handling and unit tests.
/// Intentionally avoids `⌘K` (Quick Open) and system shortcuts like ``⌘` ``.
public enum EditorShortcutMatcher {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    public static func match(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) -> EditorKeyAction? {
        let flags = modifiers.intersection(relevantModifiers)
        let key = charactersIgnoringModifiers?.lowercased()

        // Cmd+Return (main Return keyCode 36 or keypad Enter keyCode 76) -> Return to rendered paragraph
        if flags == [.command], key == "\r" || key == "\u{03}" || keyCode == 36 || keyCode == 76 {
            return .returnToReader
        }

        if flags == [.command], key == "s" {
            return .save
        }

        if flags == [.command], key == "b" {
            return .format(.bold)
        }

        if flags == [.command], key == "i" {
            return .format(.italic)
        }

        if flags == [.command], key == "e" {
            return .format(.inlineCode)
        }

        // Shift+Cmd+K -> Link (keeps Cmd+K free for Quick Open)
        if flags == [.command, .shift], key == "k" {
            return .format(.link)
        }

        // Option+Cmd+0..6 -> Clear heading / Heading 1..6 (handles non-US layouts via keyCode fallback)
        if flags == [.command, .option] {
            if let level = headingLevel(forCharacter: key, keyCode: keyCode) {
                return level == 0 ? .format(.clearHeading) : .format(.heading(level: level))
            }
        }

        return nil
    }

    private static func headingLevel(forCharacter key: String?, keyCode: UInt16) -> Int? {
        switch key {
        case "0": return 0
        case "1": return 1
        case "2": return 2
        case "3": return 3
        case "4": return 4
        case "5": return 5
        case "6": return 6
        default:
            break
        }
        switch keyCode {
        case 29: return 0
        case 18: return 1
        case 19: return 2
        case 20: return 3
        case 21: return 4
        case 23: return 5
        case 22: return 6
        default:
            return nil
        }
    }
}
