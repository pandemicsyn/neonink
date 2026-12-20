import Foundation
import NeonInkCore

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
