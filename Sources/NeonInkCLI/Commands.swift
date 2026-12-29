import Foundation

typealias Object = [String: Any]

struct Failure: Error {
    let code: String
    let message: String
    let revision: String?

    init(_ message: String, _ code: String = "invalid_arguments", revision: String? = nil) {
        self.message = message
        self.code = code
        self.revision = revision
    }

    var status: Int32 {
        switch code {
        case "invalid_arguments", "invalid_path", "payload_too_large", "unsupported_format": 64
        case "not_found": 66
        case "service_unavailable": 69
        case "conflict": 75
        case "access_denied", "write_access_required": 77
        default: 1
        }
    }
}

struct Command {
    let name: String
    let tool: String
    let operand: String?
    let required: [String]
    let optional: [String]

    init(_ name: String, _ tool: String, _ operand: String? = nil, required: [String] = [], optional: [String] = []) {
        self.name = name
        self.tool = tool
        self.operand = operand
        self.required = required
        self.optional = optional
    }

    static let metadata = ["title", "message", "agent", "session-provider", "session-id"]
    static let write = ["apply"] + metadata
    static let page = ["limit", "offset"]
    static let scope = ["library", "path-prefix", "format"]
    static let commands = [
        Command("libraries", "list_libraries"),
        Command("list", "list_documents", required: ["library"], optional: ["path-prefix", "format"] + page),
        Command("tags", "list_tags", optional: ["library", "prefix"] + page),
        Command("search", "search", "QUERY", optional: scope + ["limit"]),
        Command("metadata", "get_metadata", "LIB:PATH"),
        Command("outline", "get_outline", "LIB:PATH"),
        Command("read", "read_document", "LIB:PATH", optional: ["max-bytes"]),
        Command("section", "read_section", "LIB:PATH", required: ["id"]),
        Command("backlinks", "get_backlinks", "LIB:PATH", optional: ["limit"]),
        Command("comments", "get_comments", "LIB:PATH", optional: page + ["include-resolved", "max-messages-per-thread"]),
        Command("create", "create_document", "LIB:PATH", required: ["stdin"], optional: write),
        Command("move", "move_document", "LIB:PATH", required: ["to", "revision"], optional: ["preview-id", "allow-unrepaired-links"] + write),
        Command("update", "update_section", "LIB:PATH", required: ["section", "stdin"], optional: write),
        Command("replace", "replace_report", "LIB:PATH", required: ["revision", "stdin"], optional: write),
        Command("review", "request_review", "LIB:PATH", required: ["revision"], optional: metadata),
        Command("reply", "reply_to_comment", "LIB:PATH", required: ["thread", "revision", "message"])
    ]

    var usage: String {
        func flag(_ key: String) -> String {
            switch key {
            case "stdin", "apply", "allow-unrepaired-links": "--" + key
            case "include-resolved": "--include-resolved true|false"
            default: "--" + key + " VALUE"
            }
        }
        return ([name] + [operand].compactMap { $0 } + required.map(flag) + optional.map { "[" + flag($0) + "]" }).joined(separator: " ")
    }

    func arguments(_ words: [String]) throws -> Object {
        var input = words.makeIterator()
        var values: Object = [:], meta: Object = [:], session: Object = [:]
        var seen = Set<String>()
        var item: String?
        var literal = false
        while let word = input.next() {
            if !literal, word == "--" { literal = true; continue }
            guard !literal, word.hasPrefix("--") else {
                guard operand != nil, item == nil else { throw Failure(usage) }
                item = word
                continue
            }
            let pair = word.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            guard (required + optional).contains(key), seen.insert(key).inserted else { throw Failure("Unknown or repeated option. Use neonink \(name) --help.") }
            if key == "apply" || key == "stdin" || key == "allow-unrepaired-links" {
                guard pair.count == 1 else { throw Failure("Use --" + key + " without a value.") }
                continue
            }
            guard let value = pair.count == 2 ? String(pair[1]) : input.next(), pair.count == 2 || !value.hasPrefix("--") else { throw Failure("Supply a value for \(word).") }
            let field = key.replacingOccurrences(of: "-", with: "_")
            switch key {
            case "limit", "offset", "max-bytes", "max-messages-per-thread":
                guard let number = Int(value) else { throw Failure("Use an integer for \(word).") }
                values[field] = number
            case "include-resolved":
                guard let bool = Bool(value) else { throw Failure("Use true or false for \(word).") }
                values[field] = bool
            case "library": values["library_id"] = value
            case "to": values["destination_path"] = value
            case "revision": values["expected_revision"] = value
            case "id", "section": values["section_id"] = value
            case "thread": values["thread_id"] = value
            case "message" where name == "reply": values["body"] = value
            case "session-provider", "session-id": session[String(key.dropFirst(8))] = value
            case "title", "message", "agent": meta[key] = value
            default: values[field] = value
            }
        }
        guard seen.isSuperset(of: required), (operand == nil) == (item == nil) else { throw Failure("Usage: neonink " + usage) }
        if operand == "LIB:PATH", let item {
            let parts = item.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts.contains("") else { throw Failure("Use LIBRARY:relative/path or UUID:relative/path.") }
            values["library_id"] = String(parts[0])
            values["path"] = String(parts[1])
        } else if let item {
            values["query"] = item
        }
        if !session.isEmpty {
            guard session.count == 2 else { throw Failure("Use --session-provider and --session-id together, or omit both.") }
            meta["session"] = session
        }
        if !meta.isEmpty { values["meta"] = meta }
        if seen.contains("stdin") {
            let content = try stdinText()
            if name != "create", content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Failure("The replacement is empty. Check the input before replacing saved content.")
            }
            values["content"] = content
        }
        if optional.contains("apply") { values["preview"] = !seen.contains("apply") }
        if name == "move" {
            if seen.contains("apply"), !seen.contains("preview-id") {
                throw Failure("Preview the move first, then pass --apply and --preview-id with the returned preview_id.")
            }
            if seen.contains("allow-unrepaired-links") { values["allow_unrepaired_links"] = true }
        }
        return values
    }
}

func stdinText(limit: Int = 4 * 1024 * 1024) throws -> String {
    guard isatty(STDIN_FILENO) == 0 else { throw Failure("Pipe UTF-8 text to this command.") }
    var data = Data()
    while let chunk = try FileHandle.standardInput.read(upToCount: min(65536, limit + 1 - data.count)), !chunk.isEmpty {
        data.append(chunk)
        guard data.count <= limit else { throw Failure("Reduce the input size.", "payload_too_large") }
    }
    guard let text = String(data: data, encoding: .utf8) else { throw Failure("Use UTF-8 text.") }
    return text
}
