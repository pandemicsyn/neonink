import Foundation
import libxml2

extension NativeArticleExtractor {
    static func parse(_ data: Data, url: URL) throws -> ResearchSource {
        guard data.count <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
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
        let content = article.article ?? article.main ?? article.body ?? root
        try article.write(content)
        let markdown = article.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ResearchSource(
            url: url,
            title: article.meta["og:title"] ?? article.heading ?? article.title ?? url.host() ?? url.absoluteString,
            publisher: article.meta["og:site_name"] ?? url.host(),
            author: article.meta["author"] ?? article.meta["article:author"],
            publishedDate: article.meta["article:published_time"] ?? article.meta["datepublished"] ?? article.meta["date"] ?? article.date,
            markdown: markdown.isEmpty ? nil : markdown
        )
    }
}

/// All node pointers are borrowed for the lifetime of parse's document.
private struct ArticleHTML {
    let url: URL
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
        Self.skip.contains(node.tag) || xmlHasProp(node, "hidden") != nil || node.attribute("aria-hidden") == "true"
    }

    mutating func scan(_ node: xmlNodePtr, depth: Int = 0) throws {
        nodes += 1
        guard depth <= 128, nodes <= 50000 else { throw URLError(.dataLengthExceedsMaximum) }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return }
        switch node.tag {
        case "body": body = node
        case "article" where article == nil: article = node
        case "main" where main == nil: main = node
        case "time" where date == nil: date = node.attribute("datetime")
        case "meta":
            if let key = node.attribute("property") ?? node.attribute("name") ?? node.attribute("itemprop"),
               let value = node.attribute("content") {
                meta[key.lowercased()] = value
            }
        default: break
        }
        for child in node.children { try scan(child, depth: depth + 1) }
        if node.tag == "title" || (node.tag == "h1" && heading == nil) {
            let text = CollectedMarkdown.singleLine(plain(node))
            if !text.isEmpty {
                if node.tag == "title" { title = text } else { heading = text }
            }
        }
    }

    func plain(_ node: xmlNodePtr) -> String {
        if let text = node.text { return text }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return "" }
        if node.tag == "br" { return "\n" }
        return node.children.map { plain($0) }.joined()
    }

    mutating func line(_ paragraph: Bool = true) {
        while output.last == " " { output.removeLast() }
        guard !output.isEmpty else { return }
        if !output.hasSuffix("\n") { output += "\n" }
        if paragraph && !output.hasSuffix("\n\n") { output += "\n" }
    }

    mutating func write(_ node: xmlNodePtr) throws {
        guard output.utf8.count <= NativeArticleExtractor.byteLimit * 3 else { throw URLError(.dataLengthExceedsMaximum) }
        if let text = node.text {
            if text.first?.isWhitespace == true { space() }
            output += CollectedMarkdown.escape(CollectedMarkdown.singleLine(text))
            if text.last?.isWhitespace == true { space() }
            return
        }
        guard node.pointee.type == XML_ELEMENT_NODE, !ignored(node) else { return }
        let tag = node.tag
        switch tag {
        case "head", "img": return
        case "br": line(false); return
        case "pre", "code":
            let value = plain(node)
            let longest = value.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
            let fence = String(repeating: "`", count: max(tag == "pre" ? 3 : 1, longest + 1))
            if tag == "pre" {
                line()
                output += fence + "\n" + value + (value.hasSuffix("\n") ? "" : "\n") + fence
                line()
            } else {
                let pad = value.hasPrefix("`") || value.hasSuffix("`") ? " " : ""
                output += fence + pad + value.replacingOccurrences(of: "\n", with: " ") + pad + fence
            }
            return
        case "a":
            let label = CollectedMarkdown.escape(CollectedMarkdown.singleLine(plain(node)))
            guard !label.isEmpty else { return }
            if let href = node.attribute("href"), let link = URL(string: href, relativeTo: url)?.absoluteURL,
               NativeArticleExtractor.isEligiblePublicURL(link) {
                if output.last == "!" { output += " " }
                output += "[\(label)](<\(link.absoluteString)>)"
            } else { output += label }
            return
        case "h1", "h2", "h3", "h4", "h5", "h6":
            line()
            output += String(repeating: "#", count: Int(tag.dropFirst()) ?? 1) + " "
        case "li": line(false); output += "- "
        case "p", "div", "section", "article", "blockquote", "ul", "ol", "tr", "figure": line()
        case "td", "th": space()
        default:
            for child in node.children { try write(child) }
            return
        }
        for child in node.children { try write(child) }
        line(tag != "li")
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
