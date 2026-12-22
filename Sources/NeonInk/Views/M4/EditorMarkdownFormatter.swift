import Foundation
import NeonInkCore
import NeonInkKit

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

        if selection.length > 0 {
            let selected = nsString.substring(with: selection)

            // Preserve unwrapping when an inline code selection already spans the exact
            // interior of backticks (including CommonMark-valid spaces without newlines).
            if isInlineCodeSpecialCase,
               !selected.contains(where: \.isNewline),
               isSurrounded(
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

            let trimmedSelection = trimmedSelectionRange(selection, in: nsString)
            if trimmedSelection.length > 0 {
                let trimmedSelected = nsString.substring(with: trimmedSelection)

                // 1. Check if the trimmed selection itself starts and ends with the marker
                if isSelfWrapped(
                    trimmedSelected,
                    marker: marker,
                    isItalicSpecialCase: isItalicSpecialCase,
                    isInlineCodeSpecialCase: isInlineCodeSpecialCase
                ) {
                    let selectedNS = trimmedSelected as NSString
                    let innerRange = NSRange(location: markerLen, length: selectedNS.length - markerLen * 2)
                    let inner = selectedNS.substring(with: innerRange)
                    return EditorTextEdit(
                        replacementRange: trimmedSelection,
                        replacementText: inner,
                        resultingSelection: NSRange(location: trimmedSelection.location, length: innerRange.length),
                        actionName: actionName
                    )
                }

                // 2. Check if markers immediately surround the trimmed selection
                if isSurrounded(
                    trimmedSelection,
                    in: nsString,
                    marker: marker,
                    markerLen: markerLen,
                    isItalicSpecialCase: isItalicSpecialCase,
                    isInlineCodeSpecialCase: isInlineCodeSpecialCase
                ) {
                    let expandedRange = NSRange(
                        location: trimmedSelection.location - markerLen,
                        length: trimmedSelection.length + markerLen * 2
                    )
                    return EditorTextEdit(
                        replacementRange: expandedRange,
                        replacementText: trimmedSelected,
                        resultingSelection: NSRange(location: expandedRange.location, length: trimmedSelection.length),
                        actionName: actionName
                    )
                }

                // 3. Otherwise wrap trimmed selection so leading/trailing whitespace & newlines stay outside markers
                let wrapped = marker + trimmedSelected + marker
                return EditorTextEdit(
                    replacementRange: trimmedSelection,
                    replacementText: wrapped,
                    resultingSelection: NSRange(
                        location: trimmedSelection.location + markerLen,
                        length: trimmedSelection.length
                    ),
                    actionName: actionName
                )
            }

            // Selection contained only whitespace/newlines: insert empty markers before it
            // rather than pulling whitespace or line breaks inside the markers.
            return makeEmptyInlineWrapperEdit(
                marker: marker,
                markerLen: markerLen,
                isItalicSpecialCase: isItalicSpecialCase,
                isInlineCodeSpecialCase: isInlineCodeSpecialCase,
                actionName: actionName,
                in: nsString,
                selection: NSRange(location: selection.location, length: 0)
            )
        }

        return makeEmptyInlineWrapperEdit(
            marker: marker,
            markerLen: markerLen,
            isItalicSpecialCase: isItalicSpecialCase,
            isInlineCodeSpecialCase: isInlineCodeSpecialCase,
            actionName: actionName,
            in: nsString,
            selection: selection
        )
    }

    private static func makeEmptyInlineWrapperEdit(
        marker: String,
        markerLen: Int,
        isItalicSpecialCase: Bool,
        isInlineCodeSpecialCase: Bool,
        actionName: String,
        in nsString: NSString,
        selection: NSRange
    ) -> EditorTextEdit {
        let totalLen = nsString.length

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

    /// Trims leading and trailing whitespace and newline grapheme clusters from `selection`
    /// while preserving exact UTF-16 boundaries. Returns a collapsed zero-length range at
    /// `selection.location` when the selection contains only whitespace or newlines.
    private static func trimmedSelectionRange(_ selection: NSRange, in nsString: NSString) -> NSRange {
        guard selection.length > 0 else {
            return selection
        }
        let selected = nsString.substring(with: selection)
        guard let firstContentIndex = selected.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }),
              let lastContentIndex = selected.lastIndex(where: { !$0.isWhitespace && !$0.isNewline }) else {
            return NSRange(location: selection.location, length: 0)
        }
        let endContentIndex = selected.index(after: lastContentIndex)
        let leadingUTF16 = selected.utf16.distance(from: selected.startIndex, to: firstContentIndex)
        let contentUTF16 = selected.utf16.distance(from: firstContentIndex, to: endContentIndex)
        return NSRange(location: selection.location + leadingUTF16, length: contentUTF16)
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
        let trimmedSelection = trimmedSelectionRange(selection, in: nsString)
        if trimmedSelection.length == 0 {
            let inserted = "[](url)"
            return EditorTextEdit(
                replacementRange: trimmedSelection,
                replacementText: inserted,
                resultingSelection: NSRange(location: trimmedSelection.location + 1, length: 0),
                actionName: actionName
            )
        }

        let selected = nsString.substring(with: trimmedSelection)
        let isLikelyURL = (selected.hasPrefix("https://") || selected.hasPrefix("http://"))
            && !selected.contains(where: { $0.isWhitespace || $0.isNewline })

        if isLikelyURL {
            let inserted = "[link](\(selected))"
            return EditorTextEdit(
                replacementRange: trimmedSelection,
                replacementText: inserted,
                resultingSelection: NSRange(location: trimmedSelection.location + 1, length: 4),
                actionName: actionName
            )
        }

        let inserted = "[\(selected)](url)"
        let urlOffset = trimmedSelection.location + 1 + trimmedSelection.length + 2
        return EditorTextEdit(
            replacementRange: trimmedSelection,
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
