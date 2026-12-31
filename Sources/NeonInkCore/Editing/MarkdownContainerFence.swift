/// A fence introduced by a list item or quotation stays literal within
/// that container. An unindented paragraph can end it without a closer.
package struct MarkdownContainerFence {
    package enum Line { case body, closing, outside }

    package let language: String?
    private let quotes: Int
    private let indent: Int
    private let marker: Character
    private let count: Int

    static func skipIndent(_ rest: inout Substring, from column: Int = 0) -> Int {
        var column = column
        while let first = rest.first, first == " " || first == "\t" {
            column += first == " " ? 1 : 4 - column % 4
            rest = rest.dropFirst()
        }
        return column
    }

    static func listContent(_ rest: Substring, at column: Int) -> (column: Int, text: Substring)? {
        let digits = rest.prefix(10).prefix(while: { $0.isASCII && $0.isNumber }).count
        guard digits <= 9, let bullet = rest.dropFirst(digits).first,
              (digits == 0 ? "-*+" : ".)").contains(bullet) else { return nil }
        var text = rest.dropFirst(digits + 1)
        let end = column + digits + 1
        let start = skipIndent(&text, from: end)
        guard (1...4).contains(start - end) else { return nil }
        return (start, text)
    }

    static func isThematicBreak(_ content: Substring) -> Bool {
        guard let marker = content.first, marker == "*" || marker == "-" else { return false }
        var count = 0
        for character in content where character != " " && character != "\t" {
            guard character == marker else { return false }
            count += 1
        }
        return count >= 3
    }

    /// Track list content columns across blank lines, excluding fence bodies.
    package struct ListContext {
        private var indents: [Int] = []
        package init() {}

        @discardableResult
        package mutating func consume(_ line: String) -> (content: Substring, column: Int, indent: Int)? {
            var content = line.last?.isNewline == true ? line.dropLast() : line[...]
            let column = MarkdownContainerFence.skipIndent(&content)
            guard !content.isEmpty, content.first?.isNewline != true else { return nil }
            while let indent = indents.last, column < indent { indents.removeLast() }
            let indent = indents.last ?? 0
            guard column - indent <= 3 else { return (content, column, indent) }
            if let item = MarkdownContainerFence.listContent(content, at: column),
               !MarkdownContainerFence.isThematicBreak(content) {
                indents.append(item.column)
            }
            return (content, column, indent)
        }
    }

    package init?(_ line: String) {
        self.init(line, continuationIndent: nil)
    }

    /// A non-nil indent also permits a bare fence at the current block level.
    package init?(_ line: String, continuationIndent: Int?) {
        var width = continuationIndent ?? 0
        var rest = line[...]
        var depth = 0
        var column = Self.skipIndent(&rest)
        while !rest.isEmpty {
            guard column >= width, column - width <= 3, let first = rest.first else { return nil }
            if first == ">" {
                depth += 1
                width = 0
                rest = rest.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
                column = Self.skipIndent(&rest)
                continue
            }
            if first == "`" || first == "~" { break }
            guard let item = Self.listContent(rest, at: column) else { return nil }
            width = item.column
            column = width
            rest = item.text
        }
        guard continuationIndent != nil || depth > 0 || width > 0,
              let first = rest.first, first == "`" || first == "~" else { return nil }
        let run = rest.prefix(while: { $0 == first }).count
        guard run >= 3, first != "`" || !rest.dropFirst(run).contains("`") else { return nil }
        language = rest.dropFirst(run).split(whereSeparator: \.isWhitespace).first?.lowercased()
        quotes = depth
        indent = width
        marker = first
        count = run
    }

    package func contentAfterQuotes(_ line: String) -> Substring? {
        var rest = line[...]
        for _ in 0..<quotes {
            rest = rest.drop(while: { $0 == " " })
            guard rest.first == ">" else { return nil }
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return rest
    }

    package func classify(_ line: String) -> Line {
        guard var rest = contentAfterQuotes(line) else { return .outside }
        let columns = Self.skipIndent(&rest)
        if rest.isEmpty || rest.first?.isNewline == true { return .body }
        guard columns >= indent else { return .outside }
        let run = rest.prefix(while: { $0 == marker }).count
        if columns <= indent + 3, run >= count, rest.dropFirst(run).allSatisfy(\.isWhitespace) { return .closing }
        return .body
    }
}
