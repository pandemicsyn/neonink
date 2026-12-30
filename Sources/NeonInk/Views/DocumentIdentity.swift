import AppKit
import NeonInkCore
import SwiftUI

/// Compute once per catalog change. Filtering must never hide the part of a
/// location that distinguishes two documents, even when only one matches.
struct DocumentLocations {
    /// Reuse the catalog pass so a partial local hit doesn't require a scan
    /// of every other library on every Quick Open keystroke.
    private var stems: [UUID: Set<String>] = [:]

    func mayContain(_ needle: String, in library: UUID) -> Bool {
        guard let names = stems[library] else { return false }
        return names.contains(needle) || names.contains((needle as NSString).deletingPathExtension)
    }

    private var distinct: [DocumentID: String] = [:]
    private var needsExtension: Set<DocumentID> = []

    init(_ catalog: [UUID: [DocumentItem]] = [:]) {
        self.init(groups: catalog.values.map { $0.map(\.id) })
    }

    /// Names only have to differ within a library, so leave the other libraries' entries alone.
    /// Launch delivers one library at a time and would otherwise redo the whole catalog for each.
    mutating func update(from old: [UUID: [DocumentItem]], to new: [UUID: [DocumentItem]]) {
        for id in Set(old.keys).union(new.keys) where old[id] != new[id] {
            for item in old[id] ?? [] {
                distinct[item.id] = nil
                needsExtension.remove(item.id)
            }
            stems[id] = nil
            let fresh = DocumentLocations(groups: [(new[id] ?? []).map(\.id)])
            stems.merge(fresh.stems) { $1 }
            distinct.merge(fresh.distinct) { $1 }
            needsExtension.formUnion(fresh.needsExtension)
        }
    }

    init(groups: [[DocumentID]]) {
        for items in groups {
            let groups = Dictionary(grouping: items) { Self.stem($0).lowercased() }
            if let id = items.first?.libraryID { stems[id] = Set(groups.keys) }
            for ids in groups.values where ids.count > 1 {
                let parts = ids.map { $0.directoryPath.unicodeScalars.split(separator: "/").map(String.init) }
                // Compare from the leaf. Omit the shared tail (e.g. Field team /
                // Photography) and put the first distinguishing folder up front.
                var counts: [[String: Int]] = []
                for path in parts {
                    var suffix = ""
                    for (depth, component) in path.reversed().enumerated() {
                        if counts.count == depth { counts.append([:]) }
                        suffix = component.lowercased() + "/" + suffix
                        counts[depth][suffix, default: 0] += 1
                    }
                }
                // Elide only the shared tail. Keep at least one folder on each
                // path so a shorter path remains distinct from a nested copy.
                let shortest = parts.map(\.count).min() ?? 0
                let commonTail = counts.prefix(max(0, shortest - 1)).prefix { $0.count == 1 }.count
                let directoryCounts = Dictionary(grouping: ids, by: { $0.directoryPath.lowercased() })
                var directoriesByLabel: [String: String] = [:]
                var ambiguous = false
                for (index, id) in ids.enumerated() {
                    let path = parts[index]
                    var suffix = ""
                    for (depth, component) in path.reversed().enumerated() {
                        suffix = component.lowercased() + "/" + suffix
                        if counts[depth][suffix] == 1 {
                            distinct[id] = path.suffix(depth + 1).dropLast(commonTail).joined(separator: " › ")
                            break
                        }
                    }
                    if distinct[id] == nil {
                        distinct[id] = path.isEmpty ? "Library root" : path.dropLast(commonTail).joined(separator: " › ")
                        if directoryCounts[id.directoryPath.lowercased(), default: []].count > 1 {
                            needsExtension.insert(id)
                        }
                    }
                    if let label = distinct[id], let previous = directoriesByLabel.updateValue(id.directoryPath, forKey: label.lowercased()),
                       previous != id.directoryPath { ambiguous = true }
                }
                // Folder names can include the breadcrumb separator or equal “Library root”.
                if ambiguous {
                    for id in ids { distinct[id] = id.relativePath }
                }
            }
        }
    }

    static func stem(_ id: DocumentID) -> String {
        let name = (id.fileName as NSString).deletingPathExtension
        return name.isEmpty ? id.fileName : name
    }

    func title(_ id: DocumentID) -> String {
        let stem = Self.stem(id)
        return needsExtension.contains(id) || (id.format == .markdown && !(stem as NSString).pathExtension.isEmpty) ? id.fileName : stem
    }

    func location(_ id: DocumentID, library: String? = nil) -> String {
        // Beside its library, a file at the root doesn't need "Library root" too.
        if let library, id.directoryPath.isEmpty { return library }
        let parent = distinct[id] ?? id.directoryPath.unicodeScalars.split(separator: "/").last.map(String.init)
        return [library, parent].compactMap { $0 }.joined(separator: " › ")
    }

    /// Show the first one that fits. The whole path comes first, then shorter
    /// paths that still tell files with the same name apart.
    func breadcrumbs(_ id: DocumentID, library: String) -> [String] {
        let folders = id.directoryPath.unicodeScalars.split(separator: "/").map(String.init)
        var paths = [([library] + folders).joined(separator: " › "), location(id, library: library)]
        if !folders.isEmpty, let unique = distinct[id] { paths.append(unique) }
        return paths.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    func subtitle(_ id: DocumentID, library: String? = nil) -> String {
        let path = location(id, library: library)
        if id.format == .html {
            return path.isEmpty ? "HTML" : path + " · HTML"
        }
        if !(Self.stem(id) as NSString).pathExtension.isEmpty {
            return path.isEmpty ? "Markdown document" : "Markdown · " + path
        }
        return path.isEmpty ? "Markdown document" : path
    }
}

extension AppStore {
    /// Two folders may have identical display names. Never let their aliases
    /// stand in for each other in a cross-library picker or a review decision.
    func libraryLabel(for id: UUID) -> String {
        guard let library = library(for: id) else { return "Library" }
        let name = library.displayName
        if library.isSample { return "\(name) (Sample)" }
        guard personalLibraries.contains(where: { $0.id != id && $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) else { return name }
        // An alias can coincide with another library's folder name. Compare
        // against every root and display name before using a shortened path.
        let parts = library.rootURL.pathComponents.dropFirst()
        for index in parts.indices.reversed() {
            let suffix = parts[index...].joined(separator: "/")
            let count = parts.distance(from: index, to: parts.endIndex)
            let ambiguous = libraries.contains { other in
                guard other.id != id else { return false }
                return other.displayName.caseInsensitiveCompare(suffix) == .orderedSame ||
                    other.rootURL.pathComponents.suffix(count).joined(separator: "/").caseInsensitiveCompare(suffix) == .orderedSame
            }
            if !ambiguous { return suffix }
        }
        // Even an absolute path can be someone else's alias. Keep numbering
        // independent of sidebar order, including on case-sensitive volumes.
        let peers = libraries.filter { $0.rootPath.caseInsensitiveCompare(library.rootPath) == .orderedSame }
        if peers.count == 1, !libraries.contains(where: { $0.displayName.caseInsensitiveCompare(library.rootPath) == .orderedSame }) {
            return library.rootPath
        }
        var number = 1
        var candidate: String
        var remaining = peers.filter { $0.id.uuidString < id.uuidString }.count
        repeat {
            number += 1
            candidate = "\(library.rootPath) (\(number))"
            if !libraries.contains(where: {
                $0.displayName.caseInsensitiveCompare(candidate) == .orderedSame || $0.rootPath.caseInsensitiveCompare(candidate) == .orderedSame
            }) { remaining -= 1 }
        } while remaining >= 0
        return candidate
    }

    func displayLocation(_ id: DocumentID) -> String {
        documentLocations.location(id, library: libraryLabel(for: id.libraryID))
    }

    func revealInFinder(_ id: DocumentID) {
        guard let library = library(for: id.libraryID),
              !offlineLibraryIDs.contains(id.libraryID),
              documentsByLibrary[id.libraryID]?.contains(where: { $0.id == id }) == true else { return }
        NSWorkspace.shared.activateFileViewerSelecting([library.rootURL.appendingPathComponent(id.relativePath)])
    }
}

struct HTMLFileIcon: View {
    var body: some View {
        Image(systemName: M2FormatIcons.systemImage(for: .html))
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

struct MatchedName: View {
    let name: String
    let query: String

    var body: some View {
        var text = AttributedString(name)
        for token in query.split(whereSeparator: \.isWhitespace) {
            if let range = text.range(of: String(token), options: [.caseInsensitive, .diacriticInsensitive]) {
                text[range].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return Text(text)
    }
}
