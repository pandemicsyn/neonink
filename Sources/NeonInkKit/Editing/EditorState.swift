import Foundation
import NeonInkCore

// MARK: - Selection & Save State

/// UTF-16 selection helpers on the shared `NeonInkCore.EditorSelection` model.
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
        reason: String = "This file changed while you were editing. Compare your draft with the saved file before saving."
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
