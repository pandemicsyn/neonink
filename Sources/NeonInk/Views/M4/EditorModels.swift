import AppKit
import Foundation
import NeonInkCore

// MARK: - Selection & Save State

/// App-side UTF-16 selection helpers on the shared `NeonInkCore.EditorSelection` model.
public extension EditorSelection {
    var endLocation: Int {
        let safeLocation = max(0, location)
        let safeLength = max(0, length)
        let (end, overflow) = safeLocation.addingReportingOverflow(safeLength)
        return overflow ? Int.max : end
    }

    var isEmpty: Bool {
        length <= 0
    }

    init(_ range: NSRange) {
        if range.location == NSNotFound {
            self.init(location: 0, length: 0)
        } else {
            let safeLocation = max(0, range.location)
            let safeLength = min(max(0, range.length), Int.max - safeLocation)
            self.init(location: safeLocation, length: safeLength)
        }
    }

    /// Clamps and snaps an `NSRange` onto valid UTF-16 composed character boundaries in `nsText`.
    /// Zero-length carets always stay collapsed (`length == 0`) at the start of any enclosing
    /// grapheme cluster so insertion points never expand or clobber adjacent characters.
    static func safeRange(_ range: NSRange, in nsText: NSString) -> NSRange {
        let totalLength = nsText.length
        guard totalLength > 0, range.location != NSNotFound else {
            return NSRange(location: 0, length: 0)
        }

        let rawStart = min(max(0, range.location), totalLength)
        let clampedLength = min(max(0, range.length), totalLength - rawStart)

        if clampedLength == 0 {
            let safeStart = UTF16TextUtilities.snapToInsertionBoundary(rawStart, in: nsText)
            return NSRange(location: safeStart, length: 0)
        }

        return UTF16TextUtilities.safeRange(
            NSRange(location: rawStart, length: clampedLength),
            in: nsText
        )
    }

    /// Clamps and snaps this selection onto valid UTF-16 composed character boundaries in `text`.
    func clamped(to text: String) -> EditorSelection {
        let nsText = text as NSString
        let bounded = clamped(toUTF16Length: nsText.length)
        let safe = Self.safeRange(bounded.nsRange, in: nsText)
        return EditorSelection(safe)
    }
}

/// Controller-supplied save lifecycle state for `EditorPane`.
public enum EditorSaveState: Equatable, Sendable {
    case clean
    case dirty
    case saving
    case saved(Date?)
    case failed(String)
    case conflict

    public var hasUnsavedChanges: Bool {
        switch self {
        case .dirty, .failed, .conflict:
            return true
        case .clean, .saving, .saved:
            return false
        }
    }

    public var isSaving: Bool {
        if case .saving = self {
            return true
        }
        return false
    }

    public var failureMessage: String? {
        if case .failed(let message) = self {
            return message
        }
        return nil
    }

    public var statusLabel: String {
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

// MARK: - Draft Recovery & Conflict State

/// Controller-supplied recoverable draft state shown above the editor.
public struct EditorDraftRecoveryState: Equatable, Sendable {
    public var summary: String
    public var draftSavedAt: Date?
    public var draftByteCount: Int?
    public var canRecover: Bool
    public var canDiscard: Bool

    public init(
        summary: String = "An unsaved draft from an earlier edit was kept safely.",
        draftSavedAt: Date? = nil,
        draftByteCount: Int? = nil,
        canRecover: Bool = true,
        canDiscard: Bool = true
    ) {
        self.summary = summary
        self.draftSavedAt = draftSavedAt
        self.draftByteCount = draftByteCount
        self.canRecover = canRecover
        self.canDiscard = canDiscard
    }
}

/// Controller-supplied conflict context when disk contents diverged from the writer's draft.
public struct EditorConflictState: Equatable, Sendable {
    public var diskText: String
    public var diskRevisionLabel: String?
    public var diskModifiedAt: Date?
    public var reason: String

    public init(
        diskText: String,
        diskRevisionLabel: String? = nil,
        diskModifiedAt: Date? = nil,
        reason: String = "This file changed on disk while you were editing. Compare your draft with the disk version before saving."
    ) {
        self.diskText = EditorSourceNormalizer.normalizeToLF(diskText)
        self.diskRevisionLabel = diskRevisionLabel
        self.diskModifiedAt = diskModifiedAt
        self.reason = reason
    }

    public static func == (lhs: EditorConflictState, rhs: EditorConflictState) -> Bool {
        SourceTextCodec.utf8BytesEqual(lhs.diskText, rhs.diskText)
            && lhs.diskRevisionLabel == rhs.diskRevisionLabel
            && lhs.diskModifiedAt == rhs.diskModifiedAt
            && lhs.reason == rhs.reason
    }
}

// MARK: - Composable EditorPane State & Actions

/// Value-type presentation state supplied to `EditorPane` by an external controller.
public struct EditorPaneState: Equatable, Sendable {
    public var documentID: String
    public var documentTitle: String
    public var relativePath: String?
    public var isEditable: Bool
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
        self.saveState = saveState
        self.canSave = canSave
        self.canReturnToReader = canReturnToReader
        self.draftRecovery = draftRecovery
        self.conflict = conflict
        self.lineEndingDisplayLabel = lineEndingDisplayLabel
        self.statusMessage = statusMessage
        self.undoResetRevision = undoResetRevision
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

// MARK: - Source Normalization

/// Normalizes incoming text to exact plain LF line endings without mutating punctuation or whitespace.
public enum EditorSourceNormalizer {
    /// Converts CRLF (`\r\n`) and lone CR (`\r`) sequences into LF (`\n`), leaving all other characters untouched.
    public static func normalizeToLF(_ text: String) -> String {
        guard containsNonLFLineEndings(text) else {
            return text
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Returns true if `text` contains any CR (`0x0D`) byte, including CRLF (`\r\n`) sequences.
    public static func containsNonLFLineEndings(_ text: String) -> Bool {
        if let found = text.utf8.withContiguousStorageIfAvailable({ bytes in
            guard let start = bytes.baseAddress else { return false }
            return memchr(start, 0x0D, bytes.count) != nil
        }) { return found }
        return text.utf8.contains(0x0D)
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

        // Cmd+S -> Save
        if flags == [.command], key == "s" {
            return .save
        }

        // Cmd+B -> Bold
        if flags == [.command], key == "b" {
            return .format(.bold)
        }

        // Cmd+I -> Italic
        if flags == [.command], key == "i" {
            return .format(.italic)
        }

        // Cmd+E -> Inline Code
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
