import Darwin
import Foundation
import NeonInkDocuments

public struct NoteLink: Sendable, Equatable {
    public struct Heading: Sendable, Equatable {
        public let title: String
        public let occurrence: Int?
        public let count: Int?

        public init(title: String, occurrence: Int? = nil, count: Int? = nil) {
            self.title = title
            self.occurrence = occurrence
            self.count = count
        }
    }

    public let library: UUID?
    public let path: String
    public let heading: Heading?

    public init(library: UUID?, path: String, heading: Heading?) {
        self.library = library
        self.path = path
        self.heading = heading
    }

    public var url: URL? {
        var parts = URLComponents()
        parts.scheme = "neonink"
        parts.host = "open"
        var items = [URLQueryItem(name: library == nil ? "file" : "path", value: path)]
        if let library { items.append(.init(name: "library", value: library.uuidString)) }
        if let heading {
            items.append(.init(name: "heading", value: heading.title))
            if let occurrence = heading.occurrence, let count = heading.count {
                items.append(.init(name: "occurrence", value: String(occurrence)))
                items.append(.init(name: "count", value: String(count)))
            }
        }
        parts.queryItems = items
        // Preserve literal plus signs and keep parentheses inside Markdown link destinations.
        parts.percentEncodedQuery = parts.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
        guard let url = parts.url, NoteLink(url) == self else { return nil }
        return url
    }

    public init?(_ url: URL) {
        guard url.absoluteString.utf8.count <= 16384,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              url.absoluteString.lowercased().hasPrefix("neonink://open?"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.isEmpty, parts.fragment == nil, let items = parts.queryItems else { return nil }
        var fields: [String: String] = [:]
        for item in items {
            guard let value = item.value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  fields.updateValue(value, forKey: item.name) == nil else { return nil }
        }
        if let file = fields.removeValue(forKey: "file") {
            guard file.unicodeScalars.first == "/" else { return nil }
            library = nil
            path = file
        } else {
            guard let raw = fields.removeValue(forKey: "library"), let id = UUID(uuidString: raw),
                  let relative = fields.removeValue(forKey: "path"), relative.unicodeScalars.first != "/" else { return nil }
            library = id
            path = relative
        }
        let relative = path.unicodeScalars.dropFirst(library == nil ? 1 : 0)
        guard relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && String($0) != "." && String($0) != ".." }),
              DocumentFormat.from(fileExtension: (path as NSString).pathExtension) == .markdown else { return nil }
        if let title = fields.removeValue(forKey: "heading") {
            if let raw = fields.removeValue(forKey: "occurrence") {
                guard let n = Int(raw), let total = fields.removeValue(forKey: "count").flatMap(Int.init),
                      n > 0, n <= total else { return nil }
                heading = Heading(title: title, occurrence: n, count: total)
            } else { heading = Heading(title: title) }
        } else { heading = nil }
        guard fields.isEmpty else { return nil }
    }

    public static func command(_ arguments: [String], cwd: URL) -> URL? {
        let prefix = "--heading="
        if arguments.count == 3, arguments[2].hasPrefix(prefix) {
            return command([arguments[0], arguments[1], "--heading", String(arguments[2].dropFirst(prefix.count))], cwd: cwd)
        }
        guard arguments.count == 2 || (arguments.count == 4 && arguments[2] == "--heading"),
              arguments[0] == "open", !arguments[1].hasPrefix("-"), !arguments[1].contains("://") else { return nil }
        // Resolve the command's raw directory before Foundation can collapse
        // ".." across a symlink. Incoming URLs never perform this lookup.
        let argument = arguments[1]
        guard !argument.hasPrefix("//"), !argument.hasSuffix("/"), !argument.contains("\0") else { return nil }
        let raw = argument.unicodeScalars.first == "/" ? argument : cwd.path + "/" + argument
        let directory = (raw as NSString).deletingLastPathComponent
        let resolved: String
        if let pointer = Darwin.realpath(directory, nil) {
            defer { free(pointer) }
            guard let path = String(validatingCString: pointer) else { return nil }
            resolved = path
        } else {
            guard !(directory as NSString).pathComponents.contains("..") else { return nil }
            resolved = directory
        }
        let parent = LibraryFileSystem.canonicalDirectoryURL(for: URL(filePath: resolved, directoryHint: .isDirectory))
        let file = parent.appendingPathComponent((raw as NSString).lastPathComponent, isDirectory: false)
        let metadata = try? file.resourceValues(forKeys: [.nameKey, .isRegularFileKey, .isSymbolicLinkKey])
        let name = metadata?.isRegularFile == true && metadata?.isSymbolicLink == false ? metadata?.name : nil
        let path = parent.appendingPathComponent(name ?? file.lastPathComponent, isDirectory: false).path
        let heading = arguments.count == 4 ? Heading(title: arguments[3]) : nil
        return NoteLink(library: nil, path: path, heading: heading).url
    }
}
