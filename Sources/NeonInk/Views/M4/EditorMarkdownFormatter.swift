import Foundation
import MarkdownKit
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
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .italic:
            return makeInlineWrapperEdit(
                marker: "*",
                actionName: command.undoActionName,
                in: nsString,
                selection: safeRange
            )
        case .inlineCode:
            return makeInlineWrapperEdit(
                marker: "`",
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
        actionName: String,
        in text: NSString,
        selection: NSRange
    ) -> EditorTextEdit? {
        let trimmed = trimmedSelectionRange(selection, in: text)
        let selected = text.substring(with: trimmed)
        let width = marker.utf16.count

        func unwrap(_ range: NSRange, keeping content: String) -> EditorTextEdit {
            EditorTextEdit(
                replacementRange: range, replacementText: content,
                resultingSelection: NSRange(location: range.location, length: content.utf16.count),
                actionName: actionName
            )
        }

        func expanded(_ range: NSRange, by length: Int) -> NSRange? {
            guard range.location >= length, NSMaxRange(range) + length <= text.length else { return nil }
            let outer = NSRange(location: range.location - length, length: range.length + 2 * length)
            guard EditorSelection.safeRange(outer, in: text) == outer,
                  countConsecutive(unit: 0x5C, backwardsFrom: outer.location, in: text).isMultiple(of: 2) else { return nil }
            return outer
        }

        var delimiter = marker
        var padding = ""
        if marker == "`", selection.length > 0 {
            /// Parsing a multiline selection at column zero can turn a valid
            /// mid-paragraph span into a fence. Include its actual line prefix.
            func parsesInline(_ candidate: String, at start: Int) -> Bool {
                let lineStart = text.lineRange(for: NSRange(location: start, length: 0)).location
                let prefix = text.substring(with: NSRange(location: lineStart, length: start - lineStart))
                guard case .parsed(let document, _) = MarkdownParser(plugins: []).parseOutcome(prefix + candidate),
                      document.children.count == 1, let block = document.children.first else { return false }
                var leaf = block
                while let last = leaf.children.last { leaf = last }
                return leaf is InlineCodeNode
            }

            func completeSpan(_ range: NSRange, width: Int, inner: String) -> Bool {
                guard countConsecutive(unit: 0x60, backwardsFrom: range.location, in: text) == 0,
                      countConsecutive(unit: 0x60, forwardsFrom: NSMaxRange(range), in: text) == 0,
                      !hasTickRun(width, in: inner) else { return false }
                if !inner.contains(where: \.isNewline) {
                    return width < 3 || inner.contains("`")
                }
                return parsesInline(text.substring(with: range), at: range.location)
            }

            // Preserve spaces explicitly selected inside a code span.
            let raw = text.substring(with: selection)
            let before = countConsecutive(unit: 0x60, backwardsFrom: selection.location, in: text)
            if before > 0, !raw.hasPrefix("`"), !raw.hasSuffix("`"),
               before == countConsecutive(unit: 0x60, forwardsFrom: NSMaxRange(selection), in: text),
               let outer = expanded(selection, by: before), completeSpan(outer, width: before, inner: raw) {
                return unwrap(outer, keeping: raw)
            }

            // Consume the entire padded delimiter, even if the author chose
            // more backticks than the minimum needed around this content.
            if selected.hasPrefix("`") || selected.hasSuffix("`"),
               let padded = expanded(trimmed, by: 1),
               text.substring(with: padded) == " " + selected + " " {
                let width = countConsecutive(unit: 0x60, backwardsFrom: padded.location, in: text)
                if width > 0, width == countConsecutive(unit: 0x60, forwardsFrom: NSMaxRange(padded), in: text),
                   let outer = expanded(padded, by: width), completeSpan(outer, width: width, inner: selected) {
                    return unwrap(outer, keeping: selected)
                }
            }

            let ticks = selected.prefix { $0 == "`" }.count
            if ticks > 0, selected.utf16.count > ticks * 2,
               selected.reversed().prefix(while: { $0 == "`" }).count == ticks,
               let range = expanded(trimmed, by: 0) {
                let inner = String(selected.dropFirst(ticks).dropLast(ticks))
                if completeSpan(range, width: ticks, inner: inner) {
                    if inner.hasPrefix(" "), inner.hasSuffix(" "), inner.hasPrefix(" `") || inner.hasSuffix("` ") {
                        return unwrap(range, keeping: String(inner.dropFirst().dropLast()))
                    }
                    return unwrap(range, keeping: inner)
                }
            }

            if selected.contains("`") {
                let runs = selected.split(whereSeparator: { $0 != "`" }).map(\.count)
                let longest = runs.max() ?? 0
                // Preserve the existing command behavior for a selected fence
                // with a body. A bare run or separate spans are literal content.
                func isSelectedFence() -> Bool {
                    guard ticks >= 3, selected.hasSuffix("```"), runs.count > 1 else { return false }
                    if !selected.contains(where: \.isNewline) { return runs.count == 2 }
                    guard case .parsed(let document, _) = MarkdownParser(plugins: []).parseOutcome(selected) else { return false }
                    return document.children.count == 1 && document.children.first is CodeBlockNode
                }
                if !isSelectedFence() {
                    delimiter = String(repeating: "`", count: longest + 1)
                    if selected.hasPrefix("`") || selected.hasSuffix("`") { padding = " " }
                    if longest >= 2, selected.contains(where: \.isNewline),
                       !parsesInline(delimiter + padding + selected + padding + delimiter, at: trimmed.location) {
                        // At a block boundary three ticks may open a fence.
                        // CommonMark only closes a span on an exact run length.
                        guard let shorter = [1, 2].first(where: { !runs.contains($0) }) else { return nil }
                        delimiter = String(repeating: "`", count: shorter)
                        guard parsesInline(delimiter + padding + selected + padding + delimiter, at: trimmed.location) else { return nil }
                    }
                }
            }
        }

        if marker != "`", trimmed.length >= 2 * width, selected.hasPrefix(marker), selected.hasSuffix(marker),
           expanded(trimmed, by: 0) != nil, isSingleEmphasis(selected, marker: marker) {
            return unwrap(trimmed, keeping: String(selected.dropFirst(width).dropLast(width)))
        }

        if marker != "`" || trimmed.length == 0, let outer = expanded(trimmed, by: width),
           text.substring(with: outer) == marker + selected + marker {
            let unit: unichar = marker == "`" ? 0x60 : 0x2A
            let left = countConsecutive(unit: unit, backwardsFrom: trimmed.location, in: text)
            let right = countConsecutive(unit: unit, forwardsFrom: NSMaxRange(trimmed), in: text)
            let active = marker == "**" || (marker == "*" ? left % 2 == 1 && right % 2 == 1 : left == 1 && right == 1)
            if active, trimmed.length == 0 || isSingleEmphasis(marker + selected + marker, marker: marker) {
                return unwrap(outer, keeping: selected)
            }
        }

        return EditorTextEdit(
            replacementRange: trimmed,
            replacementText: delimiter + padding + selected + padding + delimiter,
            resultingSelection: NSRange(location: trimmed.location + delimiter.utf16.count + padding.utf16.count, length: trimmed.length),
            actionName: actionName
        )
    }

    private static func hasTickRun(_ width: Int, in value: String) -> Bool {
        value.split(whereSeparator: { $0 != "`" }).contains { $0.count == width }
    }

    private static func isSingleEmphasis(_ value: String, marker: String) -> Bool {
        if marker == "*" {
            let leading = value.prefix { $0 == "*" }.count
            let trailing = value.reversed().prefix { $0 == "*" }.count
            guard leading % 2 == 1, trailing % 2 == 1 else { return false }
        }
        guard case .parsed(let document, _) = MarkdownParser().parseOutcome(value),
              document.children.count == 1, let paragraph = document.children.first as? ParagraphNode,
              paragraph.children.count == 1, let span = paragraph.children.first else { return false }
        if marker == "*" { return span is EmphasisNode }
        return span is StrongNode || (span is EmphasisNode && span.children.count == 1 && span.children.first is StrongNode)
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
            var destination = selected.replacingOccurrences(of: "\\", with: "\\\\")
            if selected.contains(where: { "()<>".contains($0) }) {
                destination = destination.replacingOccurrences(of: "<", with: "\\<").replacingOccurrences(of: ">", with: "\\>")
                destination = "<\(destination)>"
            }
            let inserted = "[link](\(destination))"
            return EditorTextEdit(
                replacementRange: trimmedSelection,
                replacementText: inserted,
                resultingSelection: NSRange(location: trimmedSelection.location + 1, length: 4),
                actionName: actionName
            )
        }

        let label = linkLabel(selected)
        let inserted = "[\(label)](url)"
        let urlOffset = trimmedSelection.location + 1 + label.utf16.count + 2
        return EditorTextEdit(
            replacementRange: trimmedSelection,
            replacementText: inserted,
            resultingSelection: NSRange(location: urlOffset, length: 3),
            actionName: actionName
        )
    }

    /// Preserve balanced brackets and existing escapes in Markdown labels.
    private static func linkLabel(_ text: String) -> String {
        var opens: [String.Index] = []
        var unmatched = Set<String.Index>()
        var escaped = false
        var code: ArraySlice<Range<Int>> = text.contains("`") ? MarkdownReadingRanges(in: text, codeOnly: true).code[...] : []
        for i in text.indices {
            if !code.isEmpty {
                let offset = text.utf8.distance(from: text.startIndex, to: i)
                while let span = code.first, offset >= span.upperBound { code = code.dropFirst() }
                if code.first?.contains(offset) == true { continue }
            }
            if escaped { escaped = false; continue }
            switch text[i] {
            case "\\": escaped = true
            case "[": opens.append(i)
            case "]": if opens.popLast() == nil { unmatched.insert(i) }
            default: break
            }
        }
        unmatched.formUnion(opens)
        var label = ""
        for i in text.indices {
            if unmatched.contains(i) { label.append("\\") }
            label.append(text[i])
        }
        if escaped { label.append("\\") }
        return label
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
                let title = lineNS.substring(from: oldPrefixLen)
                if shouldStripOnly, let stripped = SourceHeadingExtractor.stripClosingATXHashes(title) {
                    body = stripped
                    let suffixStart = lineStart + oldPrefixLen + body.utf16.count
                    let removed = title.utf16.count - body.utf16.count
                    startDelta -= min(removed, max(0, selStart - suffixStart))
                    endDelta -= min(removed, max(0, selEnd - suffixStart))
                } else {
                    body = title
                }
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

        return ATXHeadingAnalysis(
            level: hashCount,
            prefixUTF16Length: leadingSpaces + hashCount + whitespaceCount
        )
    }
}
