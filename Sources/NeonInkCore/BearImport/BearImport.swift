import Foundation

public enum BearImport {
    static let maxEntries = 20000
    static let maxFile = 64 << 20
    static let maxBytes = 256 << 20

    public enum Failure: Error, Equatable {
        case invalidEntry(String), invalidSource, unsafePath, write, conflict(String), cleanup(String), emptySelection
    }

    public enum Warning: Equatable, Sendable {
        case checkAttachments(String), omitted(String), missing(String, String), ambiguous(String, String), renamed(String, String)
        case normalized(String, String), collision(String, String)
    }

    public struct Note: Sendable {
        public let sourcePath: String
        public let outputPath: String?
        public let locked: Bool
        public let archived: Bool
        public let trashed: Bool
    }

    public struct Preview: Sendable {
        public let destination: URL
        public let notes: [Note]
        public let notePathsByID: [String: String]
        public let warnings: [Warning]
        public var paths: [String] { payload.keys.sorted() }
        let parentID: Identity
        let payload: [String: Data]
        let timestamps: [String: Dates]
    }

    struct Dates {
        let creation: Date?
        let modified: Date?
    }

    struct Plan {
        var notes = [Note]()
        var warnings = [Warning]()
        var targets = [String: [String]]()
        var identifiers = [String: [String]]()
        var tags = [String: String]()
        var payload = [String: Data]()
        var timestamps = [String: Dates]()
        var outputs = [String: String]()
        var referenced = Set<String>()
        var reserved = Set<String>()
        var suffixes = [String: Int]()
        var budget = maxBytes
    }

    public static func preview(source: URL, destination: URL, includeArchived: Bool = false,
                               includeTrashed: Bool = false) throws -> Preview {
        let parentID = try Identity(info(parent(destination)))
        var dates = [String: Dates]()
        let files = try read(source, excluding: parentID, dates: &dates)
        let backup = source.pathExtension.lowercased() == "bear2bk"
        var plan = Plan()
        var bundles = [String: [String]]()
        var ordinary = [String]()
        for path in files.keys.sorted() {
            let parts = LibraryFileSystem.pathComponents(path)
            if parts.contains(where: { $0.unicodeScalars.first == "." || $0 == "__MACOSX" }) { plan.warnings.append(.omitted(path)); continue }
            if let i = parts.firstIndex(where: { $0.lowercased().hasSuffix(".textbundle") }) {
                bundles[parts[...i].joined(separator: "/"), default: []].append(path)
            } else if !backup {
                ordinary.append(path)
            } else if !["backup.json", "tags.json"].contains(parts.last!) { plan.warnings.append(.omitted(path)) }
        }
        for path in ordinary where isMarkdown(path) {
            let name = (path as NSString).deletingPathExtension
            try plan.addNote(path, preferred: name + ".md", metadata: [:], includeArchived: false, includeTrashed: false)
        }
        for bundle in bundles.keys.sorted() {
            let entries = bundles[bundle]!
            var metadata = [String: Any]()
            if let data = files[bundle + "/info.json"] {
                guard data.count <= 2 << 20, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw Failure.invalidEntry(bundle + "/info.json")
                }
                if let bear = json["net.shinyfrog.bear"] {
                    guard let values = bear as? [String: Any] else { throw Failure.invalidEntry(bundle + "/info.json") }
                    metadata = values
                }
            }
            let bodies = entries.filter { entry in
                let prefix = bundle + "/text."
                guard entry.hasPrefix(prefix), !entry.dropFirst(prefix.count).contains("/") else { return false }
                return DocumentFormat.from(fileExtension: (entry as NSString).pathExtension) == .markdown
            }
            let path = bodies.first ?? bundle + "/text.md"
            let name = ((backup ? (bundle as NSString).lastPathComponent : bundle) as NSString).deletingPathExtension
            try plan.addNote(path, preferred: name + ".md", metadata: metadata, includeArchived: includeArchived, includeTrashed: includeTrashed)
            if plan.notes.last?.locked == true { continue }
            guard bodies.count == 1 else { throw Failure.invalidEntry(bundle) }
            guard let output = plan.outputs[path] else { continue }
            for asset in entries where asset != path && asset != bundle + "/info.json" {
                guard let suffix = LibraryFileSystem.pathSuffix(asset, afterFolderPrefix: bundle + "/assets/") else {
                    plan.warnings.append(.omitted(asset))
                    continue
                }
                let target = (output as NSString).deletingPathExtension + "-assets/" + suffix
                try plan.addAsset(asset, target: target, data: files[asset]!)
            }
        }
        guard !plan.notes.isEmpty else { throw Failure.invalidSource }
        for path in ordinary where !isMarkdown(path) {
            try plan.addAsset(path, target: path, data: files[path]!)
        }
        for note in plan.notes {
            try Task.checkCancellation()
            guard let output = note.outputPath else { continue }
            guard let data = files[note.sourcePath], data.count <= 4 << 20, let text = String(data: data, encoding: .utf8) else {
                throw Failure.invalidEntry(note.sourcePath)
            }
            if let fallback = dates[note.sourcePath] {
                let metadata = plan.timestamps[output]
                plan.timestamps[output] = Dates(creation: metadata?.creation ?? fallback.creation, modified: metadata?.modified ?? fallback.modified)
            }
            let result = try plan.convert(text, source: note.sourcePath, output: output)
            plan.payload[output] = Data(result.utf8)
        }
        for path in ordinary where !isMarkdown(path) && !plan.referenced.contains(path) { plan.warnings.append(.omitted(path)); plan.payload[path] = nil }
        for path in plan.payload.keys {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard !plan.reserved.contains(parent.lowercased()) else { throw Failure.conflict(parent) }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return Preview(destination: destination, notes: plan.notes,
                       notePathsByID: plan.identifiers.compactMapValues { $0.count == 1 ? $0.first : nil },
                       warnings: plan.warnings, parentID: parentID, payload: plan.payload, timestamps: plan.timestamps)
    }

    static func isMarkdown(_ path: String) -> Bool {
        DocumentFormat.from(fileExtension: (path as NSString).pathExtension) == .markdown
    }
}

extension BearImport.Plan {
    mutating func addAsset(_ path: String, target: String, data: Data) throws {
        guard BearImport.safe(target), reserved.insert(target.lowercased()).inserted else { throw BearImport.Failure.conflict(target) }
        outputs[path] = target
        payload[target] = data
        budget -= data.count
    }

    mutating func addNote(_ path: String, preferred: String, metadata: [String: Any], includeArchived: Bool, includeTrashed: Bool) throws {
        func flag(_ key: String) throws -> Bool {
            guard let value = metadata[key], !(value is NSNull) else { return false }
            guard let number = value as? NSNumber else { throw BearImport.Failure.invalidEntry((path as NSString).deletingLastPathComponent + "/info.json") }
            return number.boolValue
        }
        let locked = try flag("encrypted") || flag("locked") || metadata["encryptedData"] is String
        let archived = try flag("archived")
        let trashed = try flag("trashed")
        let selected = !locked && (!archived || includeArchived) && (!trashed || includeTrashed)
        var output = preferred
        if selected {
            let key = preferred.lowercased()
            var index = suffixes[key] ?? 1
            while !reserved.insert(output.lowercased()).inserted {
                index += 1
                output = (preferred as NSString).deletingPathExtension + " (\(index)).md"
            }
            suffixes[key] = index
            guard BearImport.safe(output) else { throw BearImport.Failure.unsafePath }
            if output != preferred { warnings.append(.renamed(preferred, output)) }
            outputs[path] = output
            let title = ((preferred as NSString).lastPathComponent as NSString).deletingPathExtension
            for key in Set([title, metadata["title"] as? String ?? title].map { $0.lowercased() }) {
                targets[key, default: []].append(output)
            }
            let ids = ["bear-note-unique-identifier", "uniqueIdentifier"].compactMap { metadata[$0] as? String }
            if let id = ids.first(where: { !$0.isEmpty }) {
                identifiers[id, default: []].append(output)
                if identifiers[id]?.count == 2 { warnings.append(.ambiguous(path, id)) }
            }
            func date(_ key: String) -> Date? {
                guard let value = metadata[key] as? String else { return nil }
                return (try? Date(value, strategy: .iso8601)) ?? (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
            }
            timestamps[output] = .init(creation: date("creationDate"), modified: date("modificationDate"))
        }
        notes.append(.init(sourcePath: path, outputPath: selected ? output : nil, locked: locked, archived: archived, trashed: trashed))
    }
}
