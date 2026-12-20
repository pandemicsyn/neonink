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
        text.utf8.contains(0x0D)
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

// MARK: - Markdown Formatting Engine

/// Minimal UTF-16 text replacement computed by `EditorMarkdownFormatter` for real `UndoManager` groups.
public struct EditorTextEdit: Equatable, Hashable, Sendable {
    public let replacementRange: NSRange
    public let replacementText: String
    public let resultingSelection: NSRange
    public let actionName: String

    public init(
        replacementRange: NSRange,
        replacementText: String,
        resultingSelection: NSRange,
        actionName: String
    ) {
        self.replacementRange = replacementRange
        self.replacementText = replacementText
        self.resultingSelection = resultingSelection
        self.actionName = actionName
    }

    /// Applies this edit to a plain Swift `String` (handy for pure logic tests).
    public func applying(to source: String) -> String {
        let mutable = NSMutableString(string: source)
        let safeRange = EditorSelection.safeRange(replacementRange, in: mutable)
        mutable.replaceCharacters(in: safeRange, with: replacementText)
        return mutable as String
    }
}

/// Pure, UTF-16-safe Markdown formatting engine that computes minimal edits for undoable formatting commands.
public enum EditorMarkdownFormatter {
    public static func makeEdit(
        command: EditorMarkdownCommand,
        in source: String,
        selection: NSRange
    ) -> EditorTextEdit? {
        let nsString = source as NSString
        let safeRange = EditorSelection.safeRange(selection, in: nsString)

        switch command {
        case .bold:
            return makeInlineWrapperEdit(
                marker: "**",
                isItalicSpecialCase: false,
                isInlineCodeSpecialCase: false,
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .italic:
            return makeInlineWrapperEdit(
                marker: "*",
                isItalicSpecialCase: true,
                isInlineCodeSpecialCase: false,
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .inlineCode:
            return makeInlineWrapperEdit(
                marker: "`",
                isItalicSpecialCase: false,
                isInlineCodeSpecialCase: true,
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .link:
            return makeLinkEdit(
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .heading(let level):
            return makeHeadingEdit(
                targetLevel: min(max(1, level), 6),
                actionName: command.undoActionName,
                in: source,
                nsString: nsString,
                selection: safeRange
            )
        case .clearHeading:
            return makeHeadingEdit(
                targetLevel: nil,
                actionName: command.undoActionName,
                in: source,
                nsString: nsString,
                selection: safeRange
            )
        }
    }

    // MARK: Inline Wrappers

    private static func makeInlineWrapperEdit(
        marker: String,
        isItalicSpecialCase: Bool,
        isInlineCodeSpecialCase: Bool,
        actionName: String,
        in nsString: NSString,
        selection: NSRange
    ) -> EditorTextEdit {
        let markerLen = (marker as NSString).length
        let totalLen = nsString.length

        if selection.length > 0 {
            let selected = nsString.substring(with: selection)

            // 1. Check if selection itself starts and ends with the marker
            if isSelfWrapped(
                selected,
                marker: marker,
                isItalicSpecialCase: isItalicSpecialCase,
                isInlineCodeSpecialCase: isInlineCodeSpecialCase
            ) {
                let selectedNS = selected as NSString
                let innerRange = NSRange(location: markerLen, length: selectedNS.length - markerLen * 2)
                let inner = selectedNS.substring(with: innerRange)
                return EditorTextEdit(
                    replacementRange: selection,
                    replacementText: inner,
                    resultingSelection: NSRange(location: selection.location, length: innerRange.length),
                    actionName: actionName
                )
            }

            // 2. Check if markers immediately surround the selection
            if isSurrounded(
                selection,
                in: nsString,
                marker: marker,
                markerLen: markerLen,
                isItalicSpecialCase: isItalicSpecialCase,
                isInlineCodeSpecialCase: isInlineCodeSpecialCase
            ) {
                let expandedRange = NSRange(
                    location: selection.location - markerLen,
                    length: selection.length + markerLen * 2
                )
                return EditorTextEdit(
                    replacementRange: expandedRange,
                    replacementText: selected,
                    resultingSelection: NSRange(location: expandedRange.location, length: selection.length),
                    actionName: actionName
                )
            }

            // 3. Otherwise wrap selection and keep inner text selected
            let wrapped = marker + selected + marker
            return EditorTextEdit(
                replacementRange: selection,
                replacementText: wrapped,
                resultingSelection: NSRange(location: selection.location + markerLen, length: selection.length),
                actionName: actionName
            )
        }

        // Empty selection (caret): toggle off if seated directly between empty markers
        if selection.location >= markerLen,
           selection.location + markerLen <= totalLen,
           isSurrounded(
               selection,
               in: nsString,
               marker: marker,
               markerLen: markerLen,
               isItalicSpecialCase: isItalicSpecialCase,
               isInlineCodeSpecialCase: isInlineCodeSpecialCase
           ) {
            let emptyPairRange = NSRange(location: selection.location - markerLen, length: markerLen * 2)
            return EditorTextEdit(
                replacementRange: emptyPairRange,
                replacementText: "",
                resultingSelection: NSRange(location: emptyPairRange.location, length: 0),
                actionName: actionName
            )
        }

        // Insert empty pair and place caret between markers
        return EditorTextEdit(
            replacementRange: selection,
            replacementText: marker + marker,
            resultingSelection: NSRange(location: selection.location + markerLen, length: 0),
            actionName: actionName
        )
    }

    private static func isSelfWrapped(
        _ selected: String,
        marker: String,
        isItalicSpecialCase: Bool,
        isInlineCodeSpecialCase: Bool
    ) -> Bool {
        let markerLen = (marker as NSString).length
        let selectedLen = (selected as NSString).length
        guard selectedLen >= markerLen * 2 else { return false }
        guard selected.hasPrefix(marker), selected.hasSuffix(marker) else { return false }

        if isItalicSpecialCase {
            // Do not mistake **bold** for *italic*, while still allowing ***bold+italic*** to unwrap italic.
            let leadingStars = selected.prefix(while: { $0 == "*" }).count
            let trailingStars = selected.reversed().prefix(while: { $0 == "*" }).count
            return (leadingStars % 2 == 1) && (trailingStars % 2 == 1)
        }

        if isInlineCodeSpecialCase {
            // Do not unwrap fenced code blocks ```...``` as inline code.
            if selected.hasPrefix("```") || selected.hasSuffix("```") {
                return false
            }
        }

        return true
    }

    private static func isSurrounded(
        _ selection: NSRange,
        in nsString: NSString,
        marker: String,
        markerLen: Int,
        isItalicSpecialCase: Bool,
        isInlineCodeSpecialCase: Bool
    ) -> Bool {
        let totalLen = nsString.length
        guard selection.location >= markerLen,
              NSMaxRange(selection) + markerLen <= totalLen else {
            return false
        }

        let before = nsString.substring(with: NSRange(location: selection.location - markerLen, length: markerLen))
        let after = nsString.substring(with: NSRange(location: NSMaxRange(selection), length: markerLen))
        guard before == marker, after == marker else {
            return false
        }

        if isItalicSpecialCase {
            // Count consecutive '*' immediately adjacent on each side; odd means italic is active.
            let starsBefore = countConsecutive(unit: 0x2A, backwardsFrom: selection.location, in: nsString)
            let starsAfter = countConsecutive(unit: 0x2A, forwardsFrom: NSMaxRange(selection), in: nsString)
            return (starsBefore % 2 == 1) && (starsAfter % 2 == 1)
        }

        if isInlineCodeSpecialCase {
            let ticksBefore = countConsecutive(unit: 0x60, backwardsFrom: selection.location, in: nsString)
            let ticksAfter = countConsecutive(unit: 0x60, forwardsFrom: NSMaxRange(selection), in: nsString)
            return ticksBefore == 1 && ticksAfter == 1
        }

        return true
    }

    private static func countConsecutive(unit: unichar, backwardsFrom index: Int, in nsString: NSString) -> Int {
        var count = 0
        var cursor = index - 1
        while cursor >= 0, nsString.character(at: cursor) == unit {
            count += 1
            cursor -= 1
        }
        return count
    }

    private static func countConsecutive(unit: unichar, forwardsFrom index: Int, in nsString: NSString) -> Int {
        var count = 0
        var cursor = index
        let length = nsString.length
        while cursor < length, nsString.character(at: cursor) == unit {
            count += 1
            cursor += 1
        }
        return count
    }

    // MARK: Link

    private static func makeLinkEdit(
        actionName: String,
        in nsString: NSString,
        selection: NSRange
    ) -> EditorTextEdit {
        if selection.length == 0 {
            let inserted = "[](url)"
            return EditorTextEdit(
                replacementRange: selection,
                replacementText: inserted,
                resultingSelection: NSRange(location: selection.location + 1, length: 0),
                actionName: actionName
            )
        }

        let selected = nsString.substring(with: selection)
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLikelyURL = (trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://"))
            && !trimmed.contains(where: { $0.isWhitespace || $0.isNewline })

        if isLikelyURL {
            let inserted = "[link](\(selected))"
            return EditorTextEdit(
                replacementRange: selection,
                replacementText: inserted,
                resultingSelection: NSRange(location: selection.location + 1, length: 4),
                actionName: actionName
            )
        }

        let inserted = "[\(selected)](url)"
        let urlOffset = selection.location + 1 + selection.length + 2
        return EditorTextEdit(
            replacementRange: selection,
            replacementText: inserted,
            resultingSelection: NSRange(location: urlOffset, length: 3),
            actionName: actionName
        )
    }

    // MARK: Headings

    private static func makeHeadingEdit(
        targetLevel: Int?,
        actionName: String,
        in source: String,
        nsString: NSString,
        selection: NSRange
    ) -> EditorTextEdit? {
        let totalLength = nsString.length
        if totalLength == 0 {
            guard let targetLevel else {
                return nil
            }
            let prefix = String(repeating: "#", count: targetLevel) + " "
            let prefixLen = (prefix as NSString).length
            return EditorTextEdit(
                replacementRange: NSRange(location: 0, length: 0),
                replacementText: prefix,
                resultingSelection: NSRange(location: prefixLen, length: 0),
                actionName: actionName
            )
        }

        let (lines, _) = UTF16TextUtilities.splitLines(source)
        let trailingBlankLineStart: Int? = source.utf8.last == 0x0A ? totalLength : nil

        // Special case: caret on a virtual empty line after a trailing newline
        if let blankStart = trailingBlankLineStart,
           selection.location == blankStart,
           selection.length == 0 {
            guard let targetLevel else {
                return nil
            }
            let prefix = String(repeating: "#", count: targetLevel) + " "
            let prefixLen = (prefix as NSString).length
            return EditorTextEdit(
                replacementRange: NSRange(location: blankStart, length: 0),
                replacementText: prefix,
                resultingSelection: NSRange(location: blankStart + prefixLen, length: 0),
                actionName: actionName
            )
        }

        guard !lines.isEmpty else { return nil }

        let startLineIndex = UTF16TextUtilities.lineIndex(forUTF16Offset: selection.location, in: lines) ?? 0
        let rawEndOffset: Int
        if selection.length > 0 {
            rawEndOffset = max(selection.location, NSMaxRange(selection) - 1)
        } else {
            rawEndOffset = selection.location
        }
        let endLineIndex = UTF16TextUtilities.lineIndex(forUTF16Offset: rawEndOffset, in: lines) ?? startLineIndex
        let coveredRange = startLineIndex...max(startLineIndex, endLineIndex)
        let coveredLines = Array(lines[coveredRange])

        let analyses = coveredLines.map { analyzeATXHeadingPrefix(in: $0.text) }

        // Toggle off when every covered line already has the requested heading level
        let shouldStripOnly: Bool
        if let targetLevel {
            let nonEmptyAnalyses = coveredLines.enumerated().compactMap { idx, line -> ATXHeadingAnalysis? in
                if coveredLines.count == 1 || !line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                    return analyses[idx]
                }
                return nil
            }
            shouldStripOnly = !nonEmptyAnalyses.isEmpty && nonEmptyAnalyses.allSatisfy { $0.level == targetLevel }
        } else {
            shouldStripOnly = true
        }

        let newPrefix = (!shouldStripOnly && targetLevel != nil)
            ? (String(repeating: "#", count: targetLevel!) + " ")
            : ""

        let blockStart = coveredLines[0].fullRange.location
        let blockEnd = NSMaxRange(coveredLines[coveredLines.count - 1].fullRange)
        let replacementRange = NSRange(location: blockStart, length: blockEnd - blockStart)

        var rebuilt = String()
        rebuilt.reserveCapacity(replacementRange.length + coveredLines.count * 8)

        var startDelta = 0
        var endDelta = 0
        let selStart = selection.location
        let selEnd = NSMaxRange(selection)
        var anyLineChanged = false

        for (idx, line) in coveredLines.enumerated() {
            let analysis = analyses[idx]
            let lineStart = line.contentRange.location
            let lineNS = line.text as NSString
            let body: String
            let oldPrefixLen: Int

            if analysis.level != nil {
                oldPrefixLen = analysis.prefixUTF16Length
                body = lineNS.substring(from: oldPrefixLen)
            } else {
                oldPrefixLen = 0
                body = line.text
            }

            let effectiveNewPrefix: String
            if shouldStripOnly {
                effectiveNewPrefix = ""
            } else if coveredLines.count > 1 && line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                effectiveNewPrefix = ""
            } else {
                effectiveNewPrefix = newPrefix
            }

            let effectiveNewPrefixLen = (effectiveNewPrefix as NSString).length
            let newLineContent = effectiveNewPrefix + body
            if newLineContent != line.text {
                anyLineChanged = true
            }
            rebuilt.append(newLineContent)
            rebuilt.append(line.lineEnding)

            let delta = effectiveNewPrefixLen - oldPrefixLen
            let oldPrefixEnd = lineStart + oldPrefixLen

            if selStart >= oldPrefixEnd {
                startDelta += delta
            } else if selStart > lineStart {
                // Caret was inside the old prefix; place it cleanly at the end of the new prefix
                startDelta += (lineStart + effectiveNewPrefixLen) - selStart
            } else if selStart == lineStart {
                // Caret at column 0: move after inserted heading prefix for ergonomic typing
                if coveredLines.count == 1 && selection.length == 0 {
                    startDelta += effectiveNewPrefixLen
                }
            }

            if selEnd >= oldPrefixEnd {
                endDelta += delta
            } else if selEnd > lineStart {
                endDelta += (lineStart + effectiveNewPrefixLen) - selEnd
            } else if selEnd == lineStart && coveredLines.count == 1 && selection.length == 0 {
                endDelta += effectiveNewPrefixLen
            }
        }

        guard anyLineChanged else {
            return nil
        }

        let newBlockLength = (rebuilt as NSString).length
        let newTotalLength = totalLength - replacementRange.length + newBlockLength
        let newSelStart = min(max(blockStart, selStart + startDelta), newTotalLength)
        let newSelEnd: Int
        if selection.length == 0 {
            newSelEnd = newSelStart
        } else {
            newSelEnd = min(max(newSelStart, selEnd + endDelta), newTotalLength)
        }

        return EditorTextEdit(
            replacementRange: replacementRange,
            replacementText: rebuilt,
            resultingSelection: NSRange(location: newSelStart, length: max(0, newSelEnd - newSelStart)),
            actionName: actionName
        )
    }

    private struct ATXHeadingAnalysis {
        let level: Int?
        let prefixUTF16Length: Int
    }

    private static func analyzeATXHeadingPrefix(in line: String) -> ATXHeadingAnalysis {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        guard leadingSpaces <= 3 else {
            return ATXHeadingAnalysis(level: nil, prefixUTF16Length: 0)
        }

        let afterIndent = line.dropFirst(leadingSpaces)
        let hashCount = afterIndent.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashCount) else {
            return ATXHeadingAnalysis(level: nil, prefixUTF16Length: 0)
        }

        let afterHashes = afterIndent.dropFirst(hashCount)
        if afterHashes.isEmpty {
            return ATXHeadingAnalysis(level: hashCount, prefixUTF16Length: leadingSpaces + hashCount)
        }

        let whitespaceCount = afterHashes.prefix(while: { $0 == " " || $0 == "\t" }).count
        guard whitespaceCount > 0 else {
            return ATXHeadingAnalysis(level: nil, prefixUTF16Length: 0)
        }

        // Only consume one canonical separator space/tab (or all spaces between # and text)
        return ATXHeadingAnalysis(
            level: hashCount,
            prefixUTF16Length: leadingSpaces + hashCount + whitespaceCount
        )
    }
}

// MARK: - Conflict Merge Helpers

/// Exact UTF-8-normalized `(draftText, diskText)` pair used to validate conflict diffs and merges.
public struct EditorConflictDiffPair: Equatable, Sendable {
    public let draftText: String
    public let diskText: String

    public init(draftText: String, diskText: String) {
        self.draftText = EditorSourceNormalizer.normalizeToLF(draftText)
        self.diskText = EditorSourceNormalizer.normalizeToLF(diskText)
    }

    public static func == (lhs: EditorConflictDiffPair, rhs: EditorConflictDiffPair) -> Bool {
        SourceTextCodec.utf8BytesEqual(lhs.draftText, rhs.draftText)
            && SourceTextCodec.utf8BytesEqual(lhs.diskText, rhs.diskText)
    }
}

/// A computed conflict diff paired with the exact normalized `(draftText, diskText)` it was derived from.
public struct EditorConflictDiffSnapshot: Equatable, Sendable {
    public let inputPair: EditorConflictDiffPair
    public let result: DocumentDiffResult
    /// True when `result` is truncated, bounded, omits hunks, or has inconsistent totals
    /// so hunk-level merging must be disabled. Computed once at snapshot creation.
    public let isIncompleteComparison: Bool
    /// True only when `result` represents a complete, unclipped comparison safe for hunk merging.
    public let canMergeHunks: Bool

    public init(inputPair: EditorConflictDiffPair, result: DocumentDiffResult) {
        self.inputPair = inputPair
        self.result = result
        let incomplete = EditorConflictMerger.isIncompleteResult(result)
        self.isIncompleteComparison = incomplete
        self.canMergeHunks = result.summary.hasChanges
            && !result.summary.hasLineEndingOnlyChanges
            && !result.hunks.isEmpty
            && !incomplete
    }

    /// Returns true only when this snapshot matches the exact UTF-8 bytes of `currentPair`.
    public func matches(_ currentPair: EditorConflictDiffPair) -> Bool {
        inputPair == currentPair
    }

    /// Returns true only when this snapshot matches the exact LF-normalized UTF-8 bytes of `draftText` and `diskText`.
    public func matches(draftText: String, diskText: String) -> Bool {
        matches(EditorConflictDiffPair(draftText: draftText, diskText: diskText))
    }

    /// Calm, concise guidance shown when hunk-level merging is unavailable for an incomplete comparison.
    public var incompleteComparisonGuidance: String? {
        guard isIncompleteComparison else { return nil }
        switch result.truncationReason {
        case .inputExceedsByteLimit:
            return "This file is too large for section merging. Compare and edit the full source side by side."
        case .lineCountExceeded:
            return "This file has too many lines for section merging. Compare and edit the full source side by side."
        case .editComplexityLimitReached:
            return "Too many lines differ for section merging. Compare and edit the full source side by side."
        case .displayHunkLimitReached(let totalHunks, let shownHunks):
            return "Only \(shownHunks) of \(totalHunks) changed sections are shown, so section merging is off. Compare and edit the full source side by side."
        case .displayLineLimitReached:
            return "This comparison was clipped to stay responsive, so section merging is off. Compare and edit the full source side by side."
        case nil:
            return "This comparison is incomplete, so section merging is off. Compare and edit the full source side by side."
        }
    }
}

/// Deterministic helpers for comparing and merging "Your draft" with "On disk" in `EditorConflictView`.
public enum EditorConflictMerger {
    /// Evaluates authoritative `DocumentDiffResult` flags, summary totals, and hunk bounds in O(hunks)
    /// without rescanning full document text.
    static func isIncompleteResult(_ result: DocumentDiffResult) -> Bool {
        if result.isTruncated || result.truncationReason != nil || result.isBoundedFallback {
            return true
        }
        guard result.summary.hasChanges, !result.summary.hasLineEndingOnlyChanges else {
            return false
        }
        if result.hunks.isEmpty
            || result.summary.omittedHunks > 0
            || result.summary.displayedHunks != result.summary.totalHunks
            || result.hunks.count != result.summary.totalHunks {
            return true
        }

        var hunkAdded = 0
        var hunkRemoved = 0
        for hunk in result.hunks {
            guard hasValidHunkHeader(
                hunk,
                priorLineCount: result.summary.priorLineCount,
                currentLineCount: result.summary.currentLineCount
            ) else {
                return true
            }
            hunkAdded += hunk.addedCount
            hunkRemoved += hunk.removedCount
        }

        return hunkAdded != result.summary.addedLines || hunkRemoved != result.summary.removedLines
    }

    /// Extracts the disk-side text from a diff hunk for copying to the clipboard.
    /// Prefers added/changed disk lines when present; falls back to disk context lines if the hunk only removes lines.
    public static func diskCopyText(for hunk: DiffHunk) -> String {
        let addedLines = hunk.lines.filter { $0.kind == .added }
        if !addedLines.isEmpty {
            return addedLines.map(\.text).joined(separator: "\n")
        }
        let diskLines = hunk.lines.filter { $0.kind == .context }
        return diskLines.map(\.text).joined(separator: "\n")
    }

    /// Applies `hunk` from `snapshot` only when `snapshot` still matches the exact UTF-8 bytes
    /// of `(draftText, diskText)`, represents a complete unclipped comparison, and `hunk` validates
    /// against both live documents. Returns `nil` when stale, incomplete, or unsafe.
    public static func applyDiskHunk(
        _ hunk: DiffHunk,
        from snapshot: EditorConflictDiffSnapshot,
        toDraft draftText: String,
        diskText: String
    ) -> String? {
        let livePair = EditorConflictDiffPair(draftText: draftText, diskText: diskText)
        guard snapshot.matches(livePair),
              snapshot.canMergeHunks,
              let hunkIndex = snapshot.result.hunks.firstIndex(of: hunk) else {
            return nil
        }
        let precedingDelta = snapshot.result.hunks[..<hunkIndex].reduce(0) {
            $0 + ($1.currentLineCount - $1.priorLineCount)
        }
        return applyValidatedDiskHunk(
            hunk,
            normalizedDraft: livePair.draftText,
            normalizedDisk: livePair.diskText,
            expectedLineCounts: (snapshot.result.summary.priorLineCount, snapshot.result.summary.currentLineCount),
            precedingLineDelta: precedingDelta
        )
    }

    /// Replaces the draft lines spanned by `hunk` (computed with `prior: draftText, current: diskText`)
    /// with the corresponding disk lines, returning an exact LF-normalized merged draft.
    /// If `hunk` is clipped, out of bounds, unanchored, or mismatched, returns the LF-normalized draft unchanged.
    public static func applyDiskHunk(
        _ hunk: DiffHunk,
        toDraft draftText: String,
        diskText: String
    ) -> String {
        let normalizedDraft = EditorSourceNormalizer.normalizeToLF(draftText)
        let normalizedDisk = EditorSourceNormalizer.normalizeToLF(diskText)
        return applyValidatedDiskHunk(
            hunk,
            normalizedDraft: normalizedDraft,
            normalizedDisk: normalizedDisk,
            expectedLineCounts: nil,
            precedingLineDelta: nil
        ) ?? normalizedDraft
    }

    private struct ValidatedHunkRange {
        let priorRange: Range<Int>
        let diskRange: Range<Int>
    }

    private static func applyValidatedDiskHunk(
        _ hunk: DiffHunk,
        normalizedDraft: String,
        normalizedDisk: String,
        expectedLineCounts: (prior: Int, current: Int)?,
        precedingLineDelta: Int?
    ) -> String? {
        let draftEntries = UTF16TextUtilities.splitLines(normalizedDraft).lines
        let diskEntries = UTF16TextUtilities.splitLines(normalizedDisk).lines

        if let expectedLineCounts,
           draftEntries.count != expectedLineCounts.prior || diskEntries.count != expectedLineCounts.current {
            return nil
        }

        guard let validated = validatedHunkRange(
            hunk,
            draftEntries: draftEntries,
            diskEntries: diskEntries,
            precedingLineDelta: precedingLineDelta
        ) else {
            return nil
        }

        var draftLineTexts = draftEntries.map(\.text)
        let replacementTexts = diskEntries[validated.diskRange].map(\.text)
        let touchesEndOfDraft = validated.priorRange.upperBound == draftLineTexts.count
        let touchesEndOfDisk = validated.diskRange.upperBound == diskEntries.count

        draftLineTexts.replaceSubrange(validated.priorRange, with: replacementTexts)

        guard !draftLineTexts.isEmpty else {
            return ""
        }

        let shouldKeepTrailingNewline: Bool
        if normalizedDraft.isEmpty {
            shouldKeepTrailingNewline = normalizedDisk.hasSuffix("\n")
        } else if touchesEndOfDraft && touchesEndOfDisk {
            shouldKeepTrailingNewline = normalizedDisk.hasSuffix("\n") || normalizedDraft.hasSuffix("\n")
        } else {
            shouldKeepTrailingNewline = normalizedDraft.hasSuffix("\n")
        }

        let joined = draftLineTexts.joined(separator: "\n")
        return shouldKeepTrailingNewline ? joined + "\n" : joined
    }

    private static func hasValidHunkHeader(
        _ hunk: DiffHunk,
        priorLineCount: Int,
        currentLineCount: Int
    ) -> Bool {
        guard !hunk.lines.isEmpty,
              hunk.addedCount > 0 || hunk.removedCount > 0,
              hunk.priorLineCount >= 0,
              hunk.currentLineCount >= 0,
              hunk.addedCount >= 0,
              hunk.removedCount >= 0,
              hunk.priorLineCount > 0 || hunk.currentLineCount > 0 else {
            return false
        }
        if hunk.priorLineCount > 0 {
            guard hunk.priorStartLine >= 1,
                  hunk.priorStartLine - 1 + hunk.priorLineCount <= priorLineCount else {
                return false
            }
        }
        if hunk.currentLineCount > 0 {
            guard hunk.currentStartLine >= 1,
                  hunk.currentStartLine - 1 + hunk.currentLineCount <= currentLineCount else {
                return false
            }
        }
        return true
    }

    private static func validatedHunkRange(
        _ hunk: DiffHunk,
        draftEntries: [UTF16TextUtilities.LineEntry],
        diskEntries: [UTF16TextUtilities.LineEntry],
        precedingLineDelta: Int?
    ) -> ValidatedHunkRange? {
        guard hasValidHunkHeader(
            hunk,
            priorLineCount: draftEntries.count,
            currentLineCount: diskEntries.count
        ) else {
            return nil
        }

        var actualPriorCount = 0
        var actualCurrentCount = 0
        var actualAddedCount = 0
        var actualRemovedCount = 0
        var expectedPriorLine = hunk.priorStartLine
        var expectedCurrentLine = hunk.currentStartLine

        for line in hunk.lines {
            switch line.kind {
            case .context:
                guard let priorNum = line.priorLineNumber,
                      let currentNum = line.currentLineNumber,
                      priorNum == expectedPriorLine,
                      currentNum == expectedCurrentLine,
                      draftEntries.indices.contains(priorNum - 1),
                      diskEntries.indices.contains(currentNum - 1),
                      draftEntries[priorNum - 1].text == line.text,
                      diskEntries[currentNum - 1].text == line.text else {
                    return nil
                }
                actualPriorCount += 1
                actualCurrentCount += 1
                expectedPriorLine += 1
                expectedCurrentLine += 1
            case .removed:
                guard let priorNum = line.priorLineNumber,
                      line.currentLineNumber == nil,
                      priorNum == expectedPriorLine,
                      draftEntries.indices.contains(priorNum - 1),
                      draftEntries[priorNum - 1].text == line.text else {
                    return nil
                }
                actualPriorCount += 1
                actualRemovedCount += 1
                expectedPriorLine += 1
            case .added:
                guard line.priorLineNumber == nil,
                      let currentNum = line.currentLineNumber,
                      currentNum == expectedCurrentLine,
                      diskEntries.indices.contains(currentNum - 1),
                      diskEntries[currentNum - 1].text == line.text else {
                    return nil
                }
                actualCurrentCount += 1
                actualAddedCount += 1
                expectedCurrentLine += 1
            }
        }

        guard actualPriorCount == hunk.priorLineCount,
              actualCurrentCount == hunk.currentLineCount,
              actualAddedCount == hunk.addedCount,
              actualRemovedCount == hunk.removedCount else {
            return nil
        }

        let priorStart: Int
        let priorEnd: Int
        let diskStart: Int
        let diskEnd: Int

        if hunk.priorLineCount > 0 && hunk.currentLineCount > 0 {
            priorStart = hunk.priorStartLine - 1
            priorEnd = priorStart + hunk.priorLineCount
            diskStart = hunk.currentStartLine - 1
            diskEnd = diskStart + hunk.currentLineCount
            if let precedingLineDelta, diskStart - priorStart != precedingLineDelta {
                return nil
            }
        } else if hunk.priorLineCount == 0 && hunk.currentLineCount > 0 {
            diskStart = hunk.currentStartLine - 1
            diskEnd = diskStart + hunk.currentLineCount
            if draftEntries.isEmpty {
                priorStart = 0
            } else if let precedingLineDelta {
                priorStart = diskStart - precedingLineDelta
            } else if hunk.index == 0 {
                priorStart = diskStart
            } else {
                return nil
            }
            priorEnd = priorStart
        } else if hunk.priorLineCount > 0 && hunk.currentLineCount == 0 {
            priorStart = hunk.priorStartLine - 1
            priorEnd = priorStart + hunk.priorLineCount
            if diskEntries.isEmpty {
                diskStart = 0
            } else if let precedingLineDelta {
                diskStart = priorStart + precedingLineDelta
            } else if hunk.index == 0 {
                diskStart = priorStart
            } else {
                return nil
            }
            diskEnd = diskStart
        } else {
            return nil
        }

        guard priorStart >= 0,
              priorEnd >= priorStart,
              priorEnd <= draftEntries.count,
              diskStart >= 0,
              diskEnd >= diskStart,
              diskEnd <= diskEntries.count else {
            return nil
        }

        let startBoundaryMatches: Bool
        if priorStart == 0 && diskStart == 0 {
            startBoundaryMatches = true
        } else if priorStart > 0 && diskStart > 0 {
            startBoundaryMatches = draftEntries[priorStart - 1].text == diskEntries[diskStart - 1].text
        } else {
            startBoundaryMatches = false
        }

        let endBoundaryMatches: Bool
        if priorEnd == draftEntries.count && diskEnd == diskEntries.count {
            endBoundaryMatches = true
        } else if priorEnd < draftEntries.count && diskEnd < diskEntries.count {
            endBoundaryMatches = draftEntries[priorEnd].text == diskEntries[diskEnd].text
        } else {
            endBoundaryMatches = false
        }

        guard startBoundaryMatches, endBoundaryMatches else {
            return nil
        }

        return ValidatedHunkRange(
            priorRange: priorStart..<priorEnd,
            diskRange: diskStart..<diskEnd
        )
    }
}

// MARK: - Cursor & Document Metrics (Status Bar)

/// Cursor-only status bar summary (1-based line, 1-based grapheme column, selected grapheme count).
public struct EditorCursorMetrics: Equatable, Sendable {
    public let line: Int
    public let column: Int
    public let selectedCharacterCount: Int

    public init(line: Int, column: Int, selectedCharacterCount: Int) {
        self.line = line
        self.column = column
        self.selectedCharacterCount = selectedCharacterCount
    }
}

/// Lightweight UTF-16 line-start index for O(log L) cursor line/column lookups
/// without rescanning the full document on selection changes.
public struct EditorLineIndex: Equatable, Sendable {
    /// Sorted 0-based UTF-16 starting offsets for each line (`lineStarts[0] == 0`).
    public let lineStarts: [Int]
    public let utf16Length: Int

    public init(text: String) {
        let utf16 = text.utf16
        let totalLength = utf16.count
        self.utf16Length = totalLength

        var starts: [Int] = [0]
        if totalLength > 0 {
            var offset = 0
            for unit in utf16 {
                offset += 1
                if unit == 0x0A { // \n
                    starts.append(offset)
                }
            }
        }
        self.lineStarts = starts
    }

    public var lineCount: Int {
        lineStarts.count
    }

    /// Computes 1-based line, 1-based grapheme column, and selected grapheme count
    /// using only the indexed line start and the active line/selection slice.
    public func cursorMetrics(in text: String, selection: EditorSelection) -> EditorCursorMetrics {
        let nsString = text as NSString
        let safeSelection = EditorSelection.safeRange(
            selection.clamped(toUTF16Length: nsString.length).nsRange,
            in: nsString
        )

        var low = 0
        var high = lineStarts.count - 1
        var lineIndex = 0
        while low <= high {
            let mid = low + (high - low) / 2
            if lineStarts[mid] <= safeSelection.location {
                lineIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        let lineStart = lineStarts[lineIndex]
        let columnPrefixLength = max(0, safeSelection.location - lineStart)
        let column = columnPrefixLength > 0
            ? nsString.substring(with: NSRange(location: lineStart, length: columnPrefixLength)).count + 1
            : 1

        let selectedCharacterCount = safeSelection.length > 0
            ? nsString.substring(with: safeSelection).count
            : 0

        return EditorCursorMetrics(
            line: lineIndex + 1,
            column: column,
            selectedCharacterCount: selectedCharacterCount
        )
    }
}

/// Main-actor cache holding the latest `EditorLineIndex` for a text value so cursor-only
/// updates avoid rescanning the document.
@MainActor
final class EditorLineIndexCache {
    private var cachedText: String?
    private var cachedIndex: EditorLineIndex?
    private(set) var rebuildCount = 0

    func cursorMetrics(for text: String, selection: EditorSelection) -> EditorCursorMetrics {
        lineIndex(for: text).cursorMetrics(in: text, selection: selection)
    }

    func lineIndex(for text: String) -> EditorLineIndex {
        if let cachedText, let cachedIndex, Self.isSameText(cachedText, text) {
            return cachedIndex
        }
        let index = EditorLineIndex(text: text)
        cachedText = text
        cachedIndex = index
        rebuildCount += 1
        return index
    }

    private static func isSameText(_ lhs: String, _ rhs: String) -> Bool {
        let sameBuffer = lhs.utf8.withContiguousStorageIfAvailable { lhsBuf in
            rhs.utf8.withContiguousStorageIfAvailable { rhsBuf in
                lhsBuf.baseAddress == rhsBuf.baseAddress && lhsBuf.count == rhsBuf.count
            } ?? false
        } ?? false
        if sameBuffer {
            return true
        }
        return lhs.utf8.count == rhs.utf8.count && SourceTextCodec.utf8BytesEqual(lhs, rhs)
    }
}

/// Lightweight line/column/selection summary for the editor status bar.
public struct EditorDocumentMetrics: Equatable, Sendable {
    public let line: Int
    public let column: Int
    public let lineCount: Int
    public let characterCount: Int
    public let selectedCharacterCount: Int

    public static func compute(text: String, selection: EditorSelection) -> EditorDocumentMetrics {
        let index = EditorLineIndex(text: text)
        let cursor = index.cursorMetrics(in: text, selection: selection)
        return EditorDocumentMetrics(
            line: cursor.line,
            column: cursor.column,
            lineCount: index.lineCount,
            characterCount: text.count,
            selectedCharacterCount: cursor.selectedCharacterCount
        )
    }
}
