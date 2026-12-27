import Foundation
import Markdown
import MarkdownKit

struct ReadingBreaks: ASTPlugin {
    private struct Leaf {
        let text: String
        let replacement: String?
    }

    private var leaves: [Leaf] = []

    /// A standalone <br> starts an HTML block through the next blank line.
    /// End just those blocks so prose following the break is still Markdown.
    static func separateBlocks(_ source: String) -> String {
        guard MarkdownPrefilter.hasBreak(source) else { return source }
        var starts = IndexSet()
        func visit(_ node: any Markup, depth: Int) {
            if let block = node as? HTMLBlock, let range = node.range,
               range.upperBound.line > range.lowerBound.line,
               let first = block.rawHTML.split(separator: "\n").first, isBreak(String(first).trimmingCharacters(in: .whitespaces)) {
                starts.insert(integersIn: (range.lowerBound.line - 1)..<range.upperBound.line)
            } else if depth < 128 {
                for child in node.children { visit(child, depth: depth + 1) }
            }
        }
        visit(Document(parsing: source), depth: 0)
        guard !starts.isEmpty else { return source }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var inBreak = false
        return lines.enumerated().map { index, line in
            if starts.contains(index), index == 0 || !starts.contains(index - 1) { inBreak = true }
            if inBreak, starts.contains(index), isBreak(String(line.drop { $0 == ">" || $0 == " " || $0 == "\t" }).trimmingCharacters(in: .whitespaces)) {
                return String(line) + "\n"
            }
            inBreak = false
            return String(line)
        }.joined(separator: "\n")
    }

    init(_ source: String, dialect: MarkdownDialect) {
        func collect(_ node: any Markup, depth: Int) {
            let value: String
            let breaks: Bool
            switch node {
            case let text as Markdown.Text: value = text.string; breaks = false
            case is SoftBreak: value = " "; breaks = dialect.hardLineBreaks
            case is LineBreak: value = "\n"; breaks = dialect.hidesComments
            case let html as InlineHTML: value = html.rawHTML; breaks = Self.isBreak(value)
            case let html as HTMLBlock: value = html.rawHTML; breaks = Self.isBreak(value.trimmingCharacters(in: .whitespacesAndNewlines))
            case is Image: return
            default:
                if depth < 128 { for child in node.children { collect(child, depth: depth + 1) } }
                return
            }
            leaves.append(Leaf(text: value, replacement: breaks ? "\u{2028}" : nil))
        }
        collect(Document(parsing: source), depth: 0)
    }

    private static func isBreak(_ value: String) -> Bool {
        ["<br>", "<br/>", "<br />"].contains(value.lowercased())
    }

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        // cmark may omit ranges above an interrupting table. Verify the
        // complete ordered sequence before accepting any replacements.
        var cursor = 0
        var matched = true
        let result = AST.transform(nodes) { node in
            guard let text = node as? TextNode else { return .unchanged }
            guard cursor < leaves.count, leaves[cursor].text.utf8.elementsEqual(text.text.utf8) else {
                matched = false
                return .unchanged
            }
            defer { cursor += 1 }
            guard let replacement = leaves[cursor].replacement else { return .unchanged }
            return .skipChildren(TextNode(range: text.range, text: replacement))
        }
        return matched && cursor == leaves.count ? result : nodes
    }
}
