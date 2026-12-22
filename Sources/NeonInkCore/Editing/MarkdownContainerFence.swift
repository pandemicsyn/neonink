import Foundation

/// A fence introduced by a list item or quotation stays literal within
/// that container. An unindented paragraph can end it without a closer.
package struct MarkdownContainerFence {
    package enum Line { case body, closing, outside }

    private let quotes: Int
    private let indent: Int
    private let marker: Character
    private let count: Int

    package init?(_ line: String) {
        var rest = line[...]
        var depth = 0
        var width = 0
        while !rest.isEmpty {
            let spaces = rest.prefix(while: { $0 == " " }).count
            guard spaces <= 3 else { return nil }
            rest = rest.dropFirst(spaces)
            guard let first = rest.first else { return nil }
            if first == ">" {
                depth += 1
                width = 0
                rest = rest.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
                continue
            }
            if first == "`" || first == "~" { break }
            let digits = rest.prefix(10).prefix(while: { $0.isASCII && $0.isNumber }).count
            guard digits <= 9, let bullet = rest.dropFirst(digits).first,
                  (digits == 0 ? "-*+" : ".)").contains(bullet) else { return nil }
            rest = rest.dropFirst(digits + 1)
            let gap = rest.prefix(while: { $0 == " " || $0 == "\t" }).count
            guard (1...4).contains(gap) else { return nil }
            width += spaces + digits + 1 + gap
            rest = rest.dropFirst(gap)
        }
        guard depth > 0 || width > 0, let first = rest.first else { return nil }
        let run = rest.prefix(while: { $0 == first }).count
        guard run >= 3, first != "`" || !rest.dropFirst(run).contains("`") else { return nil }
        quotes = depth
        indent = width
        marker = first
        count = run
    }

    package func classify(_ line: String) -> Line {
        var rest = line[...]
        for _ in 0..<quotes {
            rest = rest.drop(while: { $0 == " " })
            guard rest.first == ">" else { return .outside }
            rest = rest.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        let spaces = rest.prefix(while: { $0 == " " || $0 == "\t" }).count
        rest = rest.dropFirst(spaces)
        if rest.isEmpty || rest.first?.isNewline == true { return .body }
        guard spaces >= indent else { return .outside }
        let run = rest.prefix(while: { $0 == marker }).count
        if spaces <= indent + 3, run >= count, rest.dropFirst(run).allSatisfy(\.isWhitespace) { return .closing }
        return .body
    }
}
