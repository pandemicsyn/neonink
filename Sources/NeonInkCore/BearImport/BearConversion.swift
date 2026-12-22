import Foundation

extension BearImport.Plan {
    /// Consume code and links before tags so a heading fragment or example stays literal.
    private static let token = try! NSRegularExpression(pattern:
        #"(?m)^(?:[ \t]*+(?:>|(?:[-*+]|[0-9]{1,9}[.)])(?=[ \t])))*+[ \t]*+(`{3,}+|~{3,}+)[^`\r\n]*(?:\r?\n[\s\S]*?(?:^(?:[ \t]*+>)*+[ \t]*+\1[`~]*[\t ]*\r?$|\z))?|```[^\n]*?```|``[^\n]*?``|`[^`\n]*`|\\.|\[\[([^\[\]\r\n]{1,1024})\]\]|(\[[^\[\]\r\n]{0,1024}\]\()((?:[^()\r\n]{1,1024}+|\([^()\r\n]{0,1024}+\)){1,8}+)\)|(?<![&\w/#])#([\p{L}\p{M}\p{N}_/-]++(?:[ ]++[\p{L}\p{M}\p{N}_/-]++){0,32}#(?![\w])|[\p{L}\p{M}\p{N}_/-]++)"#)

    private static func matches(_ text: String, source: String) throws -> [NSTextCheckingResult] {
        var found = [NSTextCheckingResult]()
        var failed = false
        token.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion], range: NSRange(text.startIndex..., in: text)) { match, flags, stop in
            if flags.contains(.internalError) || Task.isCancelled || found.count >= 50000 {
                failed = true
                stop.pointee = true
            } else if let match { found.append(match) }
        }
        try Task.checkCancellation()
        guard !failed else { throw BearImport.Failure.invalidEntry(source) }
        return found
    }

    mutating func convert(_ text: String, source: String, output: String) throws -> String {
        var result = ""
        let original = text as NSString
        var start = 0
        var leftover = false
        for match in try Self.matches(text, source: source) {
            func group(_ i: Int) -> String? {
                let range = match.range(at: i)
                return range.location == NSNotFound ? nil : original.substring(with: range)
            }
            let range = match.range
            var replacement = original.substring(with: range)
            if group(1) != nil, NSMaxRange(range) == original.length, replacement.contains("assets/") { leftover = true }
            if let tag = group(5) {
                let raw = String(tag.hasSuffix("#") ? tag.dropLast() : tag[...])
                var value = raw.split(separator: " ").joined(separator: "-")
                if tag.hasSuffix("#"), value.allSatisfy(\.isNumber) { value = "tag-" + value }
                if value != tag { warnings.append(.normalized("#" + tag, "#" + value)) }
                if let prior = tags[value.lowercased()], prior != raw {
                    warnings.append(.collision(prior, raw))
                } else { tags[value.lowercased()] = raw }
                replacement = "#" + value
            } else if let wiki = group(2) {
                let pair = wiki.components(separatedBy: "|")
                var title = pair[0]
                var anchor = ""
                if targets[title.lowercased()] == nil, let split = title.firstIndex(where: { $0 == "/" || $0 == "#" }) {
                    anchor = heading(String(title[title.index(after: split)...]))
                    title = String(title[..<split])
                }
                let candidates = targets[title.lowercased()] ?? []
                if let path = resolve(candidates, source: source, target: title) {
                    replacement = "[\(pair.last!)](" + relative(path, from: output) + anchor + ")"
                }
            } else if let prefix = group(3), let target = group(4) {
                let title = target.range(of: #"\s+(?:"[^"]*"|'[^']*'|\([^()]*\))$"#, options: .regularExpression)
                let end = title?.lowerBound ?? target.endIndex
                if let link = link(String(target[..<end]), source: source, output: output) {
                    replacement = prefix + link + target[end...] + ")"
                }
            }
            let gap = original.substring(with: NSRange(location: start, length: range.location - start))
            if gap.contains("assets/") { leftover = true }
            budget -= gap.utf8.count + replacement.utf8.count
            guard budget >= 0, warnings.count <= 50000 else { throw BearImport.Failure.invalidEntry(source) }
            result += gap
            result += replacement
            start = NSMaxRange(range)
        }
        if source.lowercased().contains(".textbundle/"), leftover || original.substring(from: start).contains("assets/") {
            warnings.append(.checkAttachments(source))
        }
        budget -= original.substring(from: start).utf8.count
        guard budget >= 0 else { throw BearImport.Failure.invalidEntry(source) }
        result += original.substring(from: start)
        return result
    }

    private mutating func resolve(_ paths: [String], source: String, target: String) -> String? {
        guard paths.count == 1 else {
            warnings.append(paths.isEmpty ? .missing(source, target) : .ambiguous(source, target))
            return nil
        }
        return paths.first
    }

    private mutating func link(_ target: String, source: String, output: String) -> String? {
        if target.hasPrefix("bear://"), let url = URLComponents(string: target), url.path == "/open-note" || url.host == "open-note" {
            let query = url.queryItems ?? []
            let anchor = query.first(where: { $0.name == "header" })?.value.map(heading) ?? ""
            if let id = query.first(where: { $0.name == "id" })?.value {
                return resolve(identifiers[id] ?? [], source: source, target: id).map { relative($0, from: output) + anchor }
            }
            if let title = query.first(where: { $0.name == "title" })?.value {
                return resolve(targets[title.lowercased()] ?? [], source: source, target: title).map { relative($0, from: output) + anchor }
            }
        }
        guard !target.contains(":"), !target.hasPrefix("#") else { return nil }
        let raw = target.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        let decoded = raw.components(separatedBy: "#")[0].removingPercentEncoding ?? raw
        var parts = LibraryFileSystem.pathComponents(source).dropLast()
        if decoded.unicodeScalars.first != "/" {
            for part in LibraryFileSystem.pathComponents(decoded) where part != "." {
                if part == ".." {
                    if parts.popLast() == nil { warnings.append(.missing(source, target)); return nil }
                } else { parts.append(part) }
            }
            if let path = outputs[parts.joined(separator: "/")] {
                referenced.insert(path)
                return relative(path, from: output) + fragment(raw)
            }
        }
        warnings.append(.missing(source, target))
        return nil
    }

    private func heading(_ title: String) -> String {
        "#" + (title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? title)
    }

    private func fragment(_ target: String) -> String {
        guard let index = target.firstIndex(of: "#") else { return "" }
        return target[index...].replacingOccurrences(of: " ", with: "%20")
    }

    private func relative(_ path: String, from output: String) -> String {
        var base = LibraryFileSystem.pathComponents(output).dropLast()
        var destination = LibraryFileSystem.pathComponents(path)[...]
        while !base.isEmpty, base.first == destination.first {
            base = base.dropFirst()
            destination = destination.dropFirst()
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))
        return String(repeating: "../", count: base.count) + (destination.joined(separator: "/").addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
    }
}
