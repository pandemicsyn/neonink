import Foundation
import NeonInkCore
import SwiftUI

extension EnvironmentValues {
    @Entry var completionSource: EditorCompletionSource?
}

/// Capture the catalog by value. Array storage is shared until the next scan.
struct EditorCompletionSource: Sendable, Equatable {
    let library: LibraryRecord?
    let path: String
    let items: [DocumentItem]
    let search: SearchIndexCoordinator?
    let revision: UInt64
    let metadataRevision: Int
    var libraryLabel = ""
    var locations = DocumentLocations()
    var inventoryRevision: UInt64?
    var aliasRevision: Int?
    var snapshot: LibrarySnapshot?

    static let buffer = Self(library: nil, path: "", items: [], search: nil, revision: 0, metadataRevision: 0)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.library?.id == rhs.library?.id && lhs.library?.exclusions == rhs.library?.exclusions &&
            lhs.library?.rootPath == rhs.library?.rootPath && lhs.library?.rootIdentity == rhs.library?.rootIdentity &&
            lhs.path == rhs.path && lhs.libraryLabel == rhs.libraryLabel && lhs.search === rhs.search &&
            lhs.revision == rhs.revision && lhs.metadataRevision == rhs.metadataRevision &&
            lhs.inventoryRevision == rhs.inventoryRevision && lhs.aliasRevision == rhs.aliasRevision
    }
}

extension AppStore {
    func completionSource(for id: DocumentID?) -> EditorCompletionSource {
        guard let id, let library = library(for: id.libraryID), !offlineLibraryIDs.contains(id.libraryID),
              !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library) else { return .buffer }
        return .init(library: library, path: id.relativePath, items: documentsByLibrary[id.libraryID] ?? [],
                     search: searchCoordinator, revision: libraryCatalogRevisions[id.libraryID, default: 0],
                     metadataRevision: tagRevision(in: id.libraryID),
                     libraryLabel: libraryLabel(for: id.libraryID), locations: documentLocations,
                     inventoryRevision: libraryInventoryRevisions[id.libraryID, default: 0],
                     aliasRevision: libraryIndexRevisions[id.libraryID]?.aliases ?? 0, snapshot: latestSnapshotsByLibrary[id.libraryID])
    }
}

actor EditorCompletionProvider {
    private var source: EditorCompletionSource
    private var context = CompletionContext()
    private var notes: CompletionCatalog?
    private var eligible: Set<String>?
    private var indexedTags: [String]?
    private var liveTags: (surroundings: String, names: Set<String>)?
    private var tags: CompletionCatalog?
    private var headings: (path: String, file: File?, catalog: CompletionCatalog)?

    private struct File: Equatable {
        let revision: String?
        let size: Int64
        let modifiedAt: Date?

        init?(_ source: EditorCompletionSource, _ path: String) {
            if let library = source.library, let doc = source.snapshot?.documents[DocumentID(libraryID: library.id, relativePath: path)] {
                revision = doc.revision
                size = doc.item.fileSize
                modifiedAt = nil
                return
            }
            guard let item = source.items.first(where: { $0.relativePath == path }) else { return nil }
            revision = nil
            size = item.fileSize
            modifiedAt = item.modifiedAt
        }
    }

    init(_ source: EditorCompletionSource) { self.source = source }

    func results(_ token: MarkdownCompletion, text: String, snapshot: EditorCompletionSource? = nil) async -> [CompletionRow] {
        if let snapshot, snapshot != source, !Task.isCancelled {
            // Autosave also bumps the catalog for changes to size and mtime.
            // These don't change the set of available targets.
            let inventoryChanged = snapshot.library?.exclusions != source.library?.exclusions ||
                snapshot.library?.rootPath != source.library?.rootPath || snapshot.library?.rootIdentity != source.library?.rootIdentity ||
                snapshot.inventoryRevision != source.inventoryRevision ||
                (snapshot.inventoryRevision == nil && snapshot.revision != source.revision && !snapshot.items.elementsEqual(source.items) {
                    $0.id == $1.id && $0.isCloudOnly == $1.isCloudOnly && $0.format == $1.format
                })
            if inventoryChanged { eligible = nil }
            if inventoryChanged || (snapshot.aliasRevision ?? snapshot.metadataRevision) != (source.aliasRevision ?? source.metadataRevision) ||
                snapshot.search !== source.search {
                notes = nil
            }
            if inventoryChanged || snapshot.metadataRevision != source.metadataRevision || snapshot.search !== source.search {
                indexedTags = nil
                tags = nil
            }
            // Saving this note doesn't change another note's headings.
            if inventoryChanged || snapshot.search !== source.search || headings.map({ $0.file != File(snapshot, $0.path) }) == true {
                headings = nil
            }
            source = snapshot
        }
        guard !Task.isCancelled, context.permits(token, in: text), !Task.isCancelled else { return [] }
        if case .heading("") = token.kind { return localHeadings(token, text: text) }
        guard let library = source.library else { return [] }
        let index = await source.search?.currentIndex()
        guard !Task.isCancelled else { return [] }
        if eligible == nil {
            eligible = Set(source.items.lazy.filter {
                $0.format == .markdown && !$0.isCloudOnly && !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
            }.map(\.relativePath))
        }
        guard let eligible else { return [] }
        if token.kind == .tag {
            // Autosave can index the partial tag under the caret. Replace this
            // file's memberships with the live YAML and body, omitting only
            // that token. Keep the parse across query and index revisions.
            // A letter keeps the line's indentation from becoming a code block.
            guard let range = Range(token.range, in: text) else { return [] }
            let surroundings = text.replacingCharacters(in: range, with: "x")
            if liveTags?.surroundings.utf8.elementsEqual(surroundings.utf8) != true {
                guard !Task.isCancelled else { return [] }
                let names = MarkdownMetadata.extract(from: surroundings).tagPaths
                guard !Task.isCancelled else { return [] }
                liveTags = (surroundings, names)
                tags = nil
            }
            if indexedTags == nil, let index {
                let names = try? await index.completionTags(in: library, eligible: eligible.subtracting([source.path]))
                guard !Task.isCancelled else { return [] }
                indexedTags = names
                tags = nil
            }
            if tags == nil, let liveTags {
                tags = CompletionCatalog(tags: Array(liveTags.names.union(indexedTags ?? [])))
            }
            return tags?.suggestions(for: token) ?? []
        }
        if notes == nil {
            let aliases = try? await index?.aliases(in: library.id)
            guard !Task.isCancelled else { return [] }
            let paths = source.items.map(\.relativePath)
            notes = CompletionCatalog(paths: paths, eligible: eligible, aliases: aliases ?? [:], source: source.path)
        }
        guard let notes else { return [] }
        guard case .heading(let name) = token.kind else { return notes.suggestions(for: token) }
        guard let path = notes.resolve(name), eligible.contains(path) else { return [] }
        if path == source.path { return localHeadings(token, text: text) }
        if headings?.path != path {
            guard !Task.isCancelled, let document = try? DocumentLoader.headingSource(at: path, in: library), !Task.isCancelled else { return [] }
            headings = (path, File(source, path), CompletionCatalog(document: document))
        }
        var rows = headings?.catalog.suggestions(for: token) ?? []
        for i in rows.indices { rows[i].headingDocument = path }
        return rows
    }

    private var local: (surroundings: String, catalog: CompletionCatalog)?

    private func localHeadings(_ token: MarkdownCompletion, text: String) -> [CompletionRow] {
        let surroundings = (text as NSString).replacingCharacters(in: token.range, with: "")
        if local?.surroundings.utf8.elementsEqual(surroundings.utf8) != true {
            guard !Task.isCancelled else { return [] }
            let document = DocumentLoader.preview(text, path: source.path, in: source.library)
            guard !Task.isCancelled else { return [] }
            local = (surroundings, CompletionCatalog(document: document, source: text))
        }
        return local?.catalog.suggestions(for: token) ?? []
    }
}
