import Foundation
import MarkdownKit
import NeonInkCore

extension SavedCommand {
    func localResult(_ text: String, mergeContinuations: Bool = true) -> String? {
        switch format {
        case .original: return text
        case .quote:
            let body = input == .note ? MarkdownMetadata.body(from: text) : text
            guard body.contains(where: { !$0.isWhitespace }) else { return "" }
            return body.trimmingCharacters(in: .newlines).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        case .checklist:
            guard let items = input == .note ? Self.checklistSource(in: text) : text else { return nil }
            let list = QuickOpenChecklist.render(items, mergeContinuations: input == .selection && mergeContinuations)
            return QuickOpenChecklist.standalone(list).trimmingCharacters(in: .whitespacesAndNewlines)
        case .openTasks:
            return Self.unfinishedTasks(in: input == .selection ? Self.selectedTaskSource(text) : text,
                                        mergeContinuations: input != .selection || mergeContinuations)
        default: return nil
        }
    }

    func decorated(_ result: String, sourceLink: String?, date: Date = .now, appending: Bool = false) -> String {
        let result = input == .note && appending ? MarkdownMetadata.body(from: result) : result
        guard result.contains(where: { !$0.isWhitespace }) else { return "" }
        var extras: [String] = []
        if includeSource, let sourceLink { extras.append(sourceLink) }
        if includeDate { extras.append(date.formatted(.dateTime.year().month().day())) }
        if let tag = MarkdownMetadata.validTag(tag) { extras.append("#" + tag) }
        return extras.isEmpty ? result : result + "\n\n" + extras.joined(separator: " · ")
    }

    private static func parsed(_ text: String) -> (document: DocumentNode, lines: [Substring])? {
        let body = MarkdownMetadata.body(from: text)
        guard case .parsed(let document, let diagnostics) = MarkdownParser(plugins: []).parseOutcome(body),
              diagnostics.isEmpty else { return nil }
        return (document, lines(body))
    }

    /// Match the parser's line numbers. `isNewline` also splits on form feeds and Unicode separators.
    private static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
    }

    /// Drop the indentation and quote markers that belong to a line's containers.
    private static func content(_ line: Substring, quotes: Int) -> Substring {
        var rest = line.drop(while: \.isWhitespace)
        for _ in 0..<quotes where rest.first == ">" { rest = rest.dropFirst().drop(while: \.isWhitespace) }
        return rest
    }

    private static func source(line: Int, column: Int, in lines: [Substring]) -> String? {
        guard lines.indices.contains(line - 1) else { return nil }
        return String(decoding: lines[line - 1].utf8.dropFirst(max(0, column - 1)), as: UTF8.self)
    }

    /// Read mode supplies visible markers. Give every bullet its own list
    /// item so a checked or plain one can't wrap into the preceding task.
    private static func selectedTaskSource(_ text: String) -> String {
        let source = lines(text).map { line in
            let indent = line.prefix(while: \.isWhitespace)
            let item = line[indent.endIndex...]
            guard let marker = item.firstMatch(of: /^[☐☑•]\s+/) else { return String(line) }
            let prefix = switch item.first {
            case "☐": "- [ ] "
            case "☑": "- [x] "
            default: "- • "
            }
            return String(indent) + prefix + String(item[marker.range.upperBound...])
        }.joined(separator: "\n")
        // Only outdent a selection that starts inside a list. Keep indented
        // examples after prose and the contents of fences under parser control.
        let first = source.drop(while: \.isWhitespace)
        guard first.firstMatch(of: /^(?:[-*+]|[0-9]{1,9}[.)])\s+/) != nil else { return source }
        return QuickOpenChecklist.standalone(source)
    }

    /// Parser-confirmed items exclude fenced examples. Copy the task as a
    /// bullet so the only checkbox to complete stays in the original note.
    /// Only Markdown preserves the blank line before a new paragraph. In a
    /// rendered selection the next line may be unrelated to the task.
    private static func unfinishedTasks(in text: String, mergeContinuations: Bool) -> String? {
        guard let (document, lines) = parsed(text) else { return nil }
        var tasks: [String] = []
        func visit(_ node: MarkdownNode, quotes: Int) {
            if let item = node as? ListItemNode, let start = item.range?.lowerBound,
               let match = source(line: start.line, column: start.column, in: lines)?.firstMatch(of: /^(?:[-*+]|[0-9]{1,9}[.)])\s+\[ \]\s+(.+)/) {
                var task = ["- " + match.1]
                if mergeContinuations, let end = (item.children.first as? ParagraphNode)?.range?.upperBound.line, end > start.line {
                    for line in lines[start.line..<min(end, lines.count)] {
                        let words = content(line, quotes: quotes)
                        if words.isEmpty { break }
                        task.append("  " + words)
                    }
                }
                tasks.append(task.joined(separator: "\n"))
            }
            for child in node.children { visit(child, quotes: quotes + (node is BlockQuoteNode ? 1 : 0)) }
        }
        visit(document, quotes: 0)
        return tasks.joined(separator: "\n")
    }

    private static func continuationLines(_ node: MarkdownNode) -> Range<Int>? {
        guard let item = node as? ListItemNode, let range = (item.children.first as? ParagraphNode)?.range,
              range.upperBound.line > range.lowerBound.line else { return nil }
        return range.lowerBound.line..<range.upperBound.line
    }

    /// Parse an outdented copy, but render from the original selection so
    /// replacement keeps its indentation and visible checkbox markers.
    static func selectedContinuations(_ text: String) -> IndexSet {
        guard case .parsed(let document, let diagnostics) = MarkdownParser(plugins: []).parseOutcome(selectedTaskSource(text)),
              diagnostics.isEmpty else { return [] }
        var result = IndexSet()
        func visit(_ node: MarkdownNode) {
            if let range = continuationLines(node) { result.insert(integersIn: range) }
            for child in node.children { visit(child) }
        }
        visit(document)
        return result
    }

    /// A whole note has structure that isn't an item. Leave out its
    /// properties, headings, dividers and code.
    private static func checklistSource(in text: String) -> String? {
        guard let (document, lines) = parsed(text) else { return nil }
        var unquoted = lines
        var skipped = IndexSet()
        var continuations = IndexSet()
        func visit(_ node: MarkdownNode, quotes: Int) {
            // Remove one marker per quote level, keeping list indentation
            // after the optional space. Lazy continuation lines may omit it.
            if node is BlockQuoteNode, let range = node.range {
                for index in ((range.lowerBound.line - 1)..<range.upperBound.line).clamped(to: lines.indices) {
                    let line = unquoted[index]
                    if let marker = line.firstMatch(of: /^[ \t]*>[ \t]?/) {
                        unquoted[index] = line[marker.range.upperBound...]
                    }
                }
            }
            // A wrapped list item is one task. Keep ordinary prose line-based,
            // as it is when making a checklist from selected words.
            if let range = continuationLines(node) { continuations.insert(integersIn: range) }
            if let range = node.range, node is HeaderNode || node is ThematicBreakNode || node is CodeBlockNode {
                let first = range.lowerBound.line - 1
                var last = range.upperBound.line - 1
                // A Setext heading can report the following block's first
                // line as its end. Stop at the underline itself.
                if node is HeaderNode, last > first, lines.indices.contains(last - 1),
                   content(lines[last - 1], quotes: quotes).firstMatch(of: /^(?:=+|-+)\s*$/) != nil {
                    last -= 1
                }
                if let code = node as? CodeBlockNode, let opening = source(line: first + 1, column: range.lowerBound.column, in: lines),
                   opening.hasPrefix("```") || opening.hasPrefix("~~~") {
                    // An unclosed fence can report the line after its list or quote. Count its own lines.
                    last = first + Self.lines(code.code).count - 1
                    if lines.indices.contains(last + 1),
                       content(lines[last + 1], quotes: quotes).firstMatch(of: /^(?:`{3,}|~{3,})\s*$/) != nil { last += 1 }
                }
                if last >= first { skipped.insert(integersIn: first...last) }
            }
            for child in node.children { visit(child, quotes: quotes + (node is BlockQuoteNode ? 1 : 0)) }
        }
        visit(document, quotes: 0)
        var items: [String] = []
        for index in lines.indices where !skipped.contains(index) {
            let line = unquoted[index]
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            if continuations.contains(index), !items.isEmpty {
                items[items.count - 1] += " " + line.drop(while: \.isWhitespace)
            } else {
                items.append(String(line))
            }
        }
        return items.joined(separator: "\n")
    }
}
