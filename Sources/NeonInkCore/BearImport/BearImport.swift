import Foundation

public enum BearImport {
    static let maxEntries = 20000
    static let maxFile = 64 << 20
    static let maxBytes = 256 << 20

    public enum Failure: Error, Equatable {
        case invalidEntry(String), invalidSource, unsafePath, write, conflict(String), cleanup(String), emptySelection
    }

    package enum SourceIssue: Error, Equatable, Sendable {
        case emptyExport, fileTooLarge(String), exportTooLarge, tooManyEntries, unreadable
    }

    package enum FolderNameIssue: Equatable, Sendable {
        case empty, leadingPeriod, slash, colon, controlCharacters, tooLong(Int), multiple
    }

    package struct StageLocation: Equatable, Sendable {
        package let parent: URL
        package let parentIdentity: FilesystemIdentity
        package let name: String
        package let identity: FilesystemIdentity?

        package init(parent: URL, parentIdentity: FilesystemIdentity, name: String, identity: FilesystemIdentity?) {
            self.parent = parent
            self.parentIdentity = parentIdentity
            self.name = name
            self.identity = identity
        }
    }

    package struct CleanupFailure: Error, Equatable, Sendable {
        package let stage: StageLocation
    }

    public enum Warning: Equatable, Sendable {
        case checkAttachments(String), omitted(String), missing(String, String), ambiguous(String, String), renamed(String, String)
        case normalized(String, String), collision(String, String)
    }

    package enum LinkTargetKind: Equatable, Sendable {
        case note, file, unknown
    }

    package enum DetailedWarning: Equatable, Sendable {
        package struct MissingLink: Equatable, Sendable {
            package let source: String
            package let output: String
            package let target: String
            package let linkText: String?
            package let kind: LinkTargetKind
            package let isBearID: Bool
        }

        package struct AmbiguousLink: Equatable, Sendable {
            package let source: String
            package let output: String
            package let target: String
            package let linkText: String?
            package let isBearID: Bool
            package let matches: [String]
        }

        package struct DuplicateBearID: Equatable, Sendable {
            package let id: String
            package let sources: [String]
            package let outputs: [String]
        }

        case checkAttachments(String)
        case omitted(String)
        case missingLink(MissingLink)
        case ambiguousLink(AmbiguousLink)
        case duplicateBearID(DuplicateBearID)
        case renamed(String, String)
        case normalized(String, String)
        case collision(String, String)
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
        package let detailedWarnings: [DetailedWarning]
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
        var detailedWarnings = [DetailedWarning]()
        var targets = [String: [String]]()
        var identifiers = [String: [String]]()
        var identifierSources = [String: [String]]()
        var tags = [String: String]()
        var payload = [String: Data]()
        var timestamps = [String: Dates]()
        var outputs = [String: String]()
        var referenced = Set<String>()
        var reserved = Set<String>()
        var suffixes = [String: Int]()
        var budget = maxBytes

        mutating func recordWarning(_ warning: Warning) {
            warnings.append(warning)
            switch warning {
            case .checkAttachments(let path): detailedWarnings.append(.checkAttachments(path))
            case .omitted(let path): detailedWarnings.append(.omitted(path))
            case .renamed(let old, let new): detailedWarnings.append(.renamed(old, new))
            case .normalized(let old, let new): detailedWarnings.append(.normalized(old, new))
            case .collision(let first, let second): detailedWarnings.append(.collision(first, second))
            case .missing(let source, let target):
                detailedWarnings.append(.missingLink(.init(
                    source: source, output: source, target: target, linkText: nil, kind: .unknown, isBearID: false
                )))
            case .ambiguous(let source, let target):
                detailedWarnings.append(.ambiguousLink(.init(
                    source: source, output: source, target: target, linkText: nil, isBearID: false, matches: []
                )))
            }
        }
    }

    public static func preview(source: URL, destination: URL, includeArchived: Bool = false,
                               includeTrashed: Bool = false) throws -> Preview {
        do {
            return try previewDetailed(source: source, destination: destination,
                                       includeArchived: includeArchived, includeTrashed: includeTrashed)
        } catch is SourceIssue {
            throw Failure.invalidSource
        }
    }

    package static func previewDetailed(source: URL, destination: URL, includeArchived: Bool = false,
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
            if parts.contains(where: { $0.unicodeScalars.first == "." || $0 == "__MACOSX" }) { plan.recordWarning(.omitted(path)); continue }
            if let i = parts.firstIndex(where: { $0.lowercased().hasSuffix(".textbundle") }) {
                bundles[parts[...i].joined(separator: "/"), default: []].append(path)
            } else if !backup {
                ordinary.append(path)
            } else if !["backup.json", "tags.json"].contains(parts.last!) { plan.recordWarning(.omitted(path)) }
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
                let path = entry as NSString
                return path.deletingPathExtension == bundle + "/text"
                    && DocumentFormat.from(fileExtension: path.pathExtension) == .markdown
            }
            let path = bodies.first ?? bundle + "/text.md"
            let name = ((backup ? (bundle as NSString).lastPathComponent : bundle) as NSString).deletingPathExtension
            try plan.addNote(path, preferred: name + ".md", metadata: metadata, includeArchived: includeArchived, includeTrashed: includeTrashed)
            if plan.notes.last?.locked == true { continue }
            guard bodies.count == 1 else { throw Failure.invalidEntry(bundle) }
            guard let output = plan.outputs[path] else { continue }
            for asset in entries where asset != path && asset != bundle + "/info.json" {
                guard let suffix = LibraryFileSystem.pathSuffix(asset, afterFolderPrefix: bundle + "/assets/") else {
                    plan.recordWarning(.omitted(asset))
                    continue
                }
                let target = (output as NSString).deletingPathExtension + "-assets/" + suffix
                try plan.addAsset(asset, target: target, data: files[asset]!)
            }
        }
        guard !plan.notes.isEmpty else { throw SourceIssue.emptyExport }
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
        for path in ordinary where !isMarkdown(path) && !plan.referenced.contains(path) { plan.recordWarning(.omitted(path)); plan.payload[path] = nil }
        for path in plan.payload.keys {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard !plan.reserved.contains(parent.lowercased()) else { throw Failure.conflict(parent) }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let detailedWarnings = plan.detailedWarnings.map { entry -> DetailedWarning in
            if case .duplicateBearID(let info) = entry {
                return .duplicateBearID(.init(
                    id: info.id,
                    sources: plan.identifierSources[info.id] ?? info.sources,
                    outputs: plan.identifiers[info.id] ?? info.outputs
                ))
            }
            return entry
        }
        return Preview(destination: destination, notes: plan.notes,
                       notePathsByID: plan.identifiers.compactMapValues { $0.count == 1 ? $0.first : nil },
                       warnings: plan.warnings, detailedWarnings: detailedWarnings,
                       parentID: parentID, payload: plan.payload, timestamps: plan.timestamps)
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
            if output != preferred { recordWarning(.renamed(preferred, output)) }
            outputs[path] = output
            let title = ((preferred as NSString).lastPathComponent as NSString).deletingPathExtension
            for key in Set([title, metadata["title"] as? String ?? title].map { $0.lowercased() }) {
                targets[key, default: []].append(output)
            }
            let ids = ["bear-note-unique-identifier", "uniqueIdentifier"].compactMap { metadata[$0] as? String }
            if let id = ids.first(where: { !$0.isEmpty }) {
                identifiers[id, default: []].append(output)
                identifierSources[id, default: []].append(path)
                if identifiers[id]?.count == 2 {
                    warnings.append(.ambiguous(path, id))
                    detailedWarnings.append(.duplicateBearID(.init(
                        id: id,
                        sources: identifierSources[id] ?? [path],
                        outputs: identifiers[id] ?? [output]
                    )))
                }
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
