import AppKit
import MarkdownKit
import NeonInkCore

private let tableDestination = NSAttributedString.Key("NeonInk.tableDestination")

extension MarkdownDocumentRenderer {
    /// MarkdownKit emits one plain paragraph per table cell. Retain destination
    /// metadata only when the AST accounts for the entire rendered table.
    static func annotateTableLinks(in text: NSMutableAttributedString, from table: MarkdownNode) {
        func containsLink(_ node: MarkdownNode) -> Bool {
            node is LinkNode || node.children.contains(where: containsLink)
        }
        guard containsLink(table) else { return }
        var flattened = ""
        var tableOffset = 0
        var links: [(NSRange, URL)] = []
        func visit(_ node: MarkdownNode) {
            if node is TableCellNode {
                var cell = ""
                var cellOffset = 0
                var spans: [(NSRange, URL)] = []
                func append(_ leaf: MarkdownNode) {
                    let start = cellOffset
                    if let value = (leaf as? TextNode)?.text ?? (leaf as? InlineCodeNode)?.code ?? (leaf as? MathNode)?.equation {
                        cell += value
                        cellOffset += value.utf16.count
                    } else {
                        for child in leaf.children { append(child) }
                    }
                    if let href = (leaf as? LinkNode)?.destination, let url = URL(string: href) {
                        spans.append((NSRange(location: start, length: cellOffset - start), url))
                    }
                }
                append(node)
                let line = cell.replacingOccurrences(of: "\n", with: " ")
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                let visible = (line as NSString).range(of: trimmed, options: .literal)
                for (span, url) in spans where !trimmed.isEmpty {
                    let part = NSIntersectionRange(span, visible)
                    if part.length > 0 {
                        links.append((NSRange(location: tableOffset + part.location - visible.location, length: part.length), url))
                    }
                }
                let display = (trimmed.isEmpty ? " " : trimmed) + "\n"
                flattened += display
                tableOffset += display.utf16.count
            } else {
                for child in node.children { visit(child) }
            }
        }
        visit(table)
        guard !links.isEmpty, flattened.utf8.elementsEqual(text.string.utf8) else { return }
        for (range, url) in links {
            if let note = noteURL(from: url.absoluteString) {
                text.addAttribute(.link, value: note, range: range)
            } else {
                text.addAttribute(tableDestination, value: url, range: range)
            }
        }
    }
}

public extension RenderedMarkdownDocument {
    func backlinkRange(_ occurrence: BacklinkOccurrence, revision: String?) -> NSRange? {
        guard revision == occurrence.revision, let url = URL(string: occurrence.href) else { return nil }
        let text = attributedString.string as NSString
        var runs: [NSRange] = []
        for block in blocks {
            let key: NSAttributedString.Key = block.kind == .table ? tableDestination : .link
            attributedString.enumerateAttribute(key, in: block.range) { value, range, _ in
                if (value as? URL)?.absoluteString == url.absoluteString { runs.append(range) }
            }
        }
        guard runs.count <= occurrence.labels.count else { return nil }
        // The index caps labels at 64 scalars. For separate runs the URL and
        // ordinal give exact boundaries even when the label is abbreviated.
        if runs.count == occurrence.labels.count {
            let run = runs[occurrence.index]
            guard let label = occurrence.labels[occurrence.index], !label.isEmpty else { return nil }
            let visible = text.substring(with: run)
            let prefix = String(visible.unicodeScalars.prefix(64))
            let normalized = prefix.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            if normalized == label { return run }
        }
        // Adjacent links can share a single attributed range. Require an
        // unbroken partition of every run before trusting any subrange.
        var ordinal = 0
        var result: NSRange?
        for run in runs {
            var cursor = run.location
            while cursor < NSMaxRange(run) {
                guard occurrence.labels.indices.contains(ordinal), let label = occurrence.labels[ordinal], !label.isEmpty else { return nil }
                let remaining = NSRange(location: cursor, length: NSMaxRange(run) - cursor)
                let match: NSRange
                if text.range(of: label, options: [.anchored, .literal], range: remaining).location != NSNotFound {
                    match = NSRange(location: cursor, length: label.utf16.count)
                } else {
                    let pattern = NSRegularExpression.escapedPattern(for: label).replacingOccurrences(of: " ", with: #"\s++"#)
                    guard let range = try? NSRegularExpression(pattern: pattern).firstMatch(in: text as String, options: .anchored, range: remaining)?.range else { return nil }
                    match = range
                }
                if ordinal == occurrence.index { result = match }
                cursor = NSMaxRange(match)
                ordinal += 1
            }
        }
        return ordinal == occurrence.labels.count ? result : nil
    }
}
