import Foundation
import libxml2

extension NativeArticleExtractor {
    static func parse(_ data: Data, url: URL) throws -> ResearchSource {
        guard data.count <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
        guard String(data: data, encoding: .utf8) != nil, !data.contains(0) else {
            throw URLError(.cannotDecodeContentData)
        }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        let document = data.withUnsafeBytes { buffer in
            htmlReadMemory(buffer.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(buffer.count),
                           nil, "UTF-8", Int32(options))
        }
        guard let document else { throw URLError(.cannotParseResponse) }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document) else { throw URLError(.cannotParseResponse) }
        var article = ArticleHTML(url: url)
        try article.scan(root)
        var selectionText = ""
        for content in [article.article, article.main, article.body ?? root].compactMap({ $0 }) {
            var candidate = article
            try candidate.write(content)
            try candidate.checkSize()
            if !candidate.output.isEmpty {
                selectionText = candidate.selectionText(content)
                article = candidate
                break
            }
        }
        let markdown = article.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ResearchSource(
            url: url,
            title: article.meta["og:title"] ?? article.heading ?? article.title ?? url.host() ?? url.absoluteString,
            publisher: article.meta["og:site_name"] ?? url.host(),
            author: article.meta["author"] ?? article.meta["article:author"],
            publishedDate: article.meta["article:published_time"] ?? article.meta["datepublished"] ?? article.meta["date"] ?? article.date,
            excerpts: selectionText.isEmpty ? [] : [selectionText],
            markdown: markdown.isEmpty ? nil : markdown
        )
    }
}

/// All node pointers are borrowed for the lifetime of parse's document.
private struct ArticleHTML {
    let url: URL
    var base: URL?
    var article: xmlNodePtr?
    var main: xmlNodePtr?
    var body: xmlNodePtr?
    var meta = [String: String]()
    var title: String?
    var heading: String?
    var date: String?
    var output = ""
    var nodes = 0

    private static let skip: Set<String> = [
        "nav", "aside", "footer", "script", "style", "template", "noscript", "iframe", "object",
        "embed", "video", "audio", "svg", "canvas", "form", "button", "input", "textarea", "select", "dialog"
    ]

    func ignored(_ node: xmlNodePtr) -> Bool {
        if Self.skip.contains(node.tag) || xmlHasProp(node, "hidden") != nil ||
            node.attribute("aria-hidden")?.lowercased() == "true" { return true }
        guard let style = node.attribute("style") else { return false }
        return style.lowercased().split(separator: ";").contains { declaration in
            let rule = declaration.filter { !$0.isWhitespace }.split(separator: "!").first
            return rule == "display:none" || rule == "visibility:hidden" || rule == "visibility:collapse"
        }
    }

    mutating func scan(_ node: xmlNodePtr, depth: Int = 0) throws {
        nodes += 1
        guard depth <= 128, nodes <= 50000 else { throw URLError(.dataLengthExceedsMaximum) }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return }
        switch node.tag {
        case "body": body = node
        case "article" where article == nil: article = node
        case "main" where main == nil: main = node
        case "base" where base == nil:
            if let href = node.attribute("href") {
                base = URL(string: href, relativeTo: url)?.absoluteURL
            }
        case "meta" where node.pointee.parent?.tag == "head": recordMetadata(node)
        default: break
        }
        for child in node.children { try scan(child, depth: depth + 1) }
        if node.tag == "title", title == nil { title = field(plain(node)) }
    }

    func field(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = CollectedMarkdown.singleLine(String(value.unicodeScalars.prefix(512)))
        return text.isEmpty ? nil : text
    }

    mutating func recordMetadata(_ node: xmlNodePtr, scoped: Bool = false) {
        guard let name = node.attribute("property") ?? node.attribute("name") ?? (scoped ? node.attribute("itemprop") : nil),
              let value = field(node.attribute("content")) else { return }
        let key = name.lowercased()
        if meta[key] == nil { meta[key] = value }
    }

    func plain(_ node: xmlNodePtr) -> String {
        if let text = node.text { return text }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return "" }
        if node.tag == "br" { return "\n" }
        return node.children.map { plain($0) }.joined()
    }

    private static let paragraphs: Set<String> = ["p", "div", "section", "article", "tr", "figure"]

    /// Selections need the original prose, without Markdown escapes or link destinations.
    func selectionText(_ root: xmlNodePtr) -> String {
        var text = ""
        func visit(_ node: xmlNodePtr) {
            if let value = node.text {
                text += value.components(separatedBy: .newlines).joined(separator: " ")
                return
            }
            guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node), node.tag != "head" else { return }
            let block = Self.paragraphs.contains(node.tag) || ["br", "li", "pre", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6"].contains(node.tag)
            if block { text += "\n" }
            if node.tag == "pre" { text += plain(node) }
            else { for child in node.children { visit(child) } }
            if block { text += "\n" }
            if node.tag == "td" || node.tag == "th" { text += " " }
        }
        visit(root)
        return text.split(whereSeparator: \.isNewline).map { CollectedMarkdown.singleLine(String($0)) }
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    mutating func line(_ paragraph: Bool = true) {
        while output.last == " " { output.removeLast() }
        guard !output.isEmpty else { return }
        if !output.hasSuffix("\n") { output += "\n" }
        if paragraph && !output.hasSuffix("\n\n") { output += "\n" }
    }

    func checkSize() throws {
        guard output.utf8.count <= NativeArticleExtractor.byteLimit * 3 else { throw URLError(.dataLengthExceedsMaximum) }
    }

    mutating func write(_ node: xmlNodePtr) throws {
        try checkSize()
        if let text = node.text {
            if text.first?.isWhitespace == true { space() }
            appendText(CollectedMarkdown.singleLine(text))
            if text.last?.isWhitespace == true { space() }
            return
        }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return }
        let tag = node.tag
        switch tag {
        case "meta": recordMetadata(node, scoped: true); return
        case "time" where date == nil: date = field(node.attribute("datetime"))
        case "h1" where heading == nil: heading = field(plain(node))
        default: break
        }
        switch tag {
        case "head", "img": return
        case "br": line(false); return
        case "pre", "code":
            let value = plain(node).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            guard !value.isEmpty else { return }
            let longest = value.utf8.split(whereSeparator: { $0 != 96 }).map(\.count).max() ?? 0
            // CommonMark implementations bound the length of inline delimiters.
            if longest >= 1000 { throw URLError(.cannotParseResponse) }
            let fence = String(repeating: "`", count: max(tag == "pre" ? 3 : 1, longest + 1))
            if tag == "pre" {
                line()
                output += fence + "\n" + value + (value.hasSuffix("\n") ? "" : "\n") + fence
                line()
            } else {
                if output.utf8.last == 96 { output += " " }
                let inline = value.components(separatedBy: .newlines).joined(separator: " ")
                let spaced = inline.utf8.first == 32 && inline.utf8.last == 32 && inline.utf8.contains { $0 != 32 }
                let pad = inline.utf8.first == 96 || inline.utf8.last == 96 || spaced ? " " : ""
                output += fence + pad + inline + pad + fence
            }
            return
        case "a":
            let raw = plain(node)
            if raw.first?.isWhitespace == true { space() }
            let label = CollectedMarkdown.singleLine(raw)
            guard !label.isEmpty else { return }
            if let href = node.attribute("href"), let link = URL(string: href, relativeTo: base ?? url)?.absoluteURL,
               NativeArticleExtractor.isEligiblePublicURL(link) {
                if output.last == "!" { output += " " }
                output += "[\(CollectedMarkdown.escape(label))](<\(link.absoluteString)>)"
            } else { appendText(label) }
            if raw.last?.isWhitespace == true { space() }
            return
        case "h1", "h2", "h3", "h4", "h5", "h6":
            line()
            guard !plain(node).allSatisfy(\.isWhitespace) else { return }
            output += String(repeating: "#", count: Int(tag.dropFirst()) ?? 1) + " "
            for child in node.children { try writeHeading(child) }
            line()
            return
        case "blockquote":
            line()
            try prefixedBlock(node, first: "> ", continuation: "> ")
            line()
            return
        case "ul", "ol":
            line()
            var number = Int(node.attribute("start") ?? "") ?? 1
            if !(0...999999999).contains(number) { number = 1 }
            var indent = ""
            for item in node.children {
                guard item.pointee.type == XML_ELEMENT_NODE, !ignored(item) else { continue }
                guard item.tag == "li" else {
                    try prefixedBlock(item, first: indent, continuation: indent, includeRoot: true)
                    line(false)
                    continue
                }
                let marker = tag == "ol" ? "\(number). " : "- "
                indent = String(repeating: " ", count: marker.count)
                try prefixedBlock(item, first: marker, continuation: indent)
                line(false)
                number = min(number + 1, 999999999)
            }
            line()
            return
        case _ where Self.paragraphs.contains(tag): line()
        case "td", "th":
            space()
            for child in node.children { try write(child) }
            return
        default:
            for child in node.children { try write(child) }
            return
        }
        for child in node.children { try write(child) }
        line()
    }

    mutating func writeHeading(_ node: xmlNodePtr) throws {
        if node.text != nil { try write(node); return }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return }
        switch node.tag {
        case "a", "code": try write(node)
        case "br": space()
        default:
            for child in node.children { try writeHeading(child) }
        }
    }

    mutating func prefixedBlock(_ node: xmlNodePtr, first: String, continuation: String, includeRoot: Bool = false) throws {
        var outer = ""
        swap(&outer, &output)
        if includeRoot { try write(node) } else { for child in node.children { try write(child) } }
        while output.last == "\n" { output.removeLast() }
        swap(&outer, &output)
        if !outer.isEmpty {
            output += first + outer.replacingOccurrences(of: "\n", with: "\n" + continuation)
        }
        try checkSize()
    }

    mutating func appendText(_ text: String) {
        let prefix = Array(output.utf8.reversed().prefix(10).prefix(while: { $0 != 10 }))
        output += CollectedMarkdown.escapeProse(text, reversedPrefix: prefix)
    }

    mutating func space() {
        if let last = output.last, !last.isWhitespace { output += " " }
    }
}

private extension UnsafeMutablePointer where Pointee == xmlNode {
    var tag: String { String(cString: pointee.name) }
    var text: String? {
        guard pointee.type == XML_TEXT_NODE, let content = pointee.content else { return nil }
        return String(cString: content)
    }

    var children: UnfoldSequence<xmlNodePtr, xmlNodePtr?> {
        sequence(state: pointee.children) { current in
            defer { current = current?.pointee.next }
            return current
        }
    }

    func attribute(_ key: String) -> String? {
        guard let value = xmlHasProp(self, key)?.pointee.children?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}
