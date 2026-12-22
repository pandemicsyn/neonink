import Foundation
import NeonInkCore
import NeonInkKit

// MARK: - Cursor & Line Metrics (Status Bar)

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

    /// Offsets immediately after a removed newline disappear, including the
    /// start of the following line when the edit joins two paragraphs.
    init(updating index: EditorLineIndex, range: NSRange, replacement: String) {
        var starts = index.lineStarts
        var offset = range.location
        var inserted: [Int] = []
        for unit in replacement.utf16 {
            offset += 1
            if unit == 0x0A { inserted.append(offset) }
        }
        let delta = offset - NSMaxRange(range)
        let start = index.lineNumber(at: range.location) + 1
        let end = index.lineNumber(at: NSMaxRange(range)) + 1
        if delta != 0 {
            for i in end..<starts.count { starts[i] += delta }
        }
        if start != end || !inserted.isEmpty {
            starts.replaceSubrange(start..<end, with: inserted)
        }
        lineStarts = starts
        utf16Length = index.utf16Length + delta
    }

    private func lineNumber(at offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            if lineStarts[mid] <= offset { low = mid + 1 }
            else { high = mid - 1 }
        }
        return max(0, high)
    }

    /// Computes 1-based line, 1-based grapheme column, and selected grapheme count
    /// using only the indexed line start and the active line/selection slice.
    public func cursorMetrics(in text: String, selection: EditorSelection) -> EditorCursorMetrics {
        let nsString = text as NSString
        let safeSelection = EditorSelection.safeRange(
            selection.clamped(toUTF16Length: nsString.length).nsRange,
            in: nsString
        )

        let lineIndex = lineNumber(at: safeSelection.location)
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

/// Main-actor cache holding the latest `EditorLineIndex` and last `(text, selection)`
/// `EditorCursorMetrics` so repeated view evaluations and cursor-only updates avoid
/// rescanning the document or re-counting large selections.
@MainActor
final class EditorLineIndexCache {
    private var cachedText: String?
    private var cachedIndex: EditorLineIndex?
    private var cachedSelection: EditorSelection?
    private var cachedMetrics: EditorCursorMetrics?

    #if DEBUG
        private let indexBuilder: (String) -> EditorLineIndex
        private let metricsBuilder: (EditorLineIndex, String, EditorSelection) -> EditorCursorMetrics
    #endif

    init() {
        #if DEBUG
            self.indexBuilder = { EditorLineIndex(text: $0) }
            self.metricsBuilder = { index, text, selection in
                index.cursorMetrics(in: text, selection: selection)
            }
        #endif
    }

    #if DEBUG
        init(
            indexBuilder: @escaping (String) -> EditorLineIndex,
            metricsBuilder: @escaping (EditorLineIndex, String, EditorSelection) -> EditorCursorMetrics
        ) {
            self.indexBuilder = indexBuilder
            self.metricsBuilder = metricsBuilder
        }
    #endif

    func cursorMetrics(for text: String, selection: EditorSelection) -> EditorCursorMetrics {
        let index = lineIndex(for: text)
        if let cachedSelection, let cachedMetrics, cachedSelection == selection {
            return cachedMetrics
        }
        #if DEBUG
            let metrics = metricsBuilder(index, text, selection)
        #else
            let metrics = index.cursorMetrics(in: text, selection: selection)
        #endif
        cachedSelection = selection
        cachedMetrics = metrics
        return metrics
    }

    func applyEdit(to previous: String, range: NSRange, replacement: String, result: String) {
        guard let cachedText, let cachedIndex, Self.sharesContiguousUTF8Buffer(cachedText, previous) else { return }
        self.cachedIndex = EditorLineIndex(updating: cachedIndex, range: range, replacement: replacement)
        self.cachedText = result
        cachedSelection = nil
        cachedMetrics = nil
    }

    func lineIndex(for text: String) -> EditorLineIndex {
        if let cachedText, let cachedIndex {
            if Self.sharesContiguousUTF8Buffer(cachedText, text) {
                return cachedIndex
            }
            if cachedText.utf8.count == text.utf8.count,
               SourceTextCodec.utf8BytesEqual(cachedText, text) {
                self.cachedText = text
                return cachedIndex
            }
        }
        #if DEBUG
            let index = indexBuilder(text)
        #else
            let index = EditorLineIndex(text: text)
        #endif
        cachedText = text
        cachedIndex = index
        cachedSelection = nil
        cachedMetrics = nil
        return index
    }

    private static func sharesContiguousUTF8Buffer(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.withContiguousStorageIfAvailable { lhsBuf in
            rhs.utf8.withContiguousStorageIfAvailable { rhsBuf in
                lhsBuf.baseAddress == rhsBuf.baseAddress && lhsBuf.count == rhsBuf.count
            } ?? false
        } ?? false
    }
}
