import Foundation

/// Opaque source fingerprints. The workspace never stores folded passages.
public struct MarkdownFoldID: Hashable, Codable, Sendable {
    package let digest: Data

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard value.utf8.count == 44, let bytes = Data(base64Encoded: value), bytes.count == 32 else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid fold fingerprint")
        }
        digest = bytes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(digest.base64EncodedString())
    }

    package init(_ digest: Data) {
        self.digest = digest
    }
}

public struct DocumentFolds: Codable, Hashable, Sendable {
    private struct Entry: Codable, Hashable, Sendable {
        let path: String
        let ids: Set<MarkdownFoldID>
    }

    private var entries: [Entry] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        // This optional cache must never invalidate its enclosing library.
        guard var container = try? decoder.unkeyedContainer() else { return }
        while !container.isAtEnd, container.currentIndex < 128 {
            guard let item = try? container.superDecoder() else { break }
            if let entry = try? Entry(from: item) { self[entry.path] = entry.ids }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries)
    }

    public subscript(path: String) -> Set<MarkdownFoldID> {
        get { entries.first { $0.path == path }?.ids ?? [] }
        set {
            entries.removeAll { $0.path == path }
            guard !newValue.isEmpty, path.utf8.count <= 4096 else { return }
            // Evict the least recently updated note. Select a deterministic subset on overflow.
            let ids = newValue.count <= 256 ? newValue : Set(newValue.sorted { $0.digest.lexicographicallyPrecedes($1.digest) }.prefix(256))
            entries.append(Entry(path: path, ids: ids))
            if entries.count > 128 { entries.removeFirst(entries.count - 128) }
        }
    }

    package mutating func rename(_ paths: [String: String]) {
        let destinations = Set(paths.values)
        entries = entries.compactMap { entry in
            if let path = paths[entry.path] {
                return path.utf8.count <= 4096 ? Entry(path: path, ids: entry.ids) : nil
            }
            return destinations.contains(entry.path) ? nil : entry
        }
    }
}
