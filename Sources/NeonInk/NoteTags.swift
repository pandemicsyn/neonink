import Foundation
import NeonInkCore

/// Capture the destination when the action is invoked, including for a
/// right-click on a row other than the open note.
struct NoteTagRequest: Identifiable {
    static let learnedKey = "NeonInk.hasAddedTag"
    let id: DocumentID
    let library: LibraryRecord
    let initialTag: String
    private let selectedTag: String?
    private let origin: CommandSelection?

    @MainActor init?(_ id: DocumentID, in store: AppStore, tag: String? = nil, query: String = "") {
        guard store.canTag(id), let library = store.library(for: id.libraryID) else { return nil }
        self.id = id
        self.library = library
        initialTag = tag ?? query
        selectedTag = tag
        origin = id == store.currentDocumentID ? CommandSelection(store) : nil
    }

    @MainActor func load(in store: AppStore) async throws -> (CommandDestination, NoteTagOptions) {
        guard store.canTag(id), DocumentDownload.matches(library, store.library(for: id.libraryID)) else {
            throw CommandDestination.Failure.changed
        }
        let note = try await CommandDestination.preview(id, in: store, origin: origin)
        guard !note.hasDraft else { throw CommandDestination.Failure.draft }
        guard note.writable else { throw CommandDestination.Failure.readOnly }
        let options = await NoteTagOptions.load(source: store.completionSource(for: id), text: note.text, including: selectedTag)
        try Task.checkCancellation()
        guard store.canTag(id), DocumentDownload.matches(library, store.library(for: id.libraryID)) else {
            throw CommandDestination.Failure.changed
        }
        return (note, options)
    }
}

struct NoteTagOptions: Sendable {
    struct Choice: Equatable {
        let name: String
        var isNew = false
    }

    let available: [String]
    let existing: Set<String>

    /// Only offer tags from this library. Ignore its on-disk entry for this
    /// file since the editor can be ahead of the last save.
    @concurrent static func load(source: EditorCompletionSource, text: String, including selectedTag: String?) async -> Self {
        let current = MarkdownMetadata.extract(from: text)
        var names = current.tagPaths
        // Browse Tags can show every library. Keep the user's explicit choice
        // first even if only a partial match exists in the destination.
        if let selectedTag, let name = MarkdownMetadata.validTag(selectedTag) { names.insert(MarkdownMetadata.key(name)) }
        if let library = source.library, let index = await source.search?.currentIndex() {
            let otherNotes = source.items.lazy.filter {
                $0.format == .markdown && !$0.isCloudOnly && $0.relativePath != source.path &&
                    !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
            }.map(\.relativePath)
            if let others = try? await index.completionTags(in: library, eligible: Set(otherNotes)) {
                names.formUnion(others)
            }
        }
        // A path like #2026/winter also appears under 2026 in Browse Tags,
        // but a number on its own is not a valid tag.
        return Self(available: names.filter { MarkdownMetadata.validTag($0) == $0 }.sorted(),
                    existing: Set(current.tags.map(MarkdownMetadata.key)))
    }

    func suggestions(_ input: String) -> (rows: [Choice], hint: String?) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard name.utf8.count <= 256 else { return ([], "Try a shorter tag name.") }
        let key = MarkdownMetadata.key(name)
        if existing.contains(key) { return ([], "This note already has #\(name).") }
        var rows: [Choice] = []
        let exact = available.contains(key)
        if exact { rows.append(Choice(name: key)) }
        let create: Bool
        switch MarkdownMetadata.validateTag(trimmed) {
        case .success: create = !exact
        case .failure(.tooDeep): return ([], "Try fewer levels in your tag.")
        case .failure: create = false
        }
        for tag in available where tag != key && !existing.contains(tag) && (key.isEmpty || tag.contains(key)) {
            rows.append(Choice(name: tag))
            if rows.count == (create ? 3 : 4) { break }
        }
        if create { rows.append(Choice(name: name, isNew: true)) }
        if !rows.isEmpty { return (rows, nil) }
        if !name.isEmpty { return ([], "Try a name like travel or travel/iceland.") }
        return ([], existing.isEmpty ? "Type a name for your first tag." : "Type a name for a new tag.")
    }
}

extension AppStore {
    func canTag(_ id: DocumentID) -> Bool {
        guard id.format == .markdown, noteDrafts.active == nil, !organizingItem, !hasPendingReaderOpen,
              let library = library(for: id.libraryID), !library.isSample,
              !offlineLibraryIDs.contains(id.libraryID), blockedMismatchedRootByLibrary[id.libraryID] == nil,
              !LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, exclusions: library.exclusions),
              latestSnapshotsByLibrary[id.libraryID]?.documents[id]?.item.isCloudOnly != true else { return false }
        if id != currentDocumentID { return true }
        guard !isPresentingWhatsNew, !researchCoversReader, loadedDocument?.id == id, !sourceEditor.isOpening,
              !sourceEditor.hasRecoverableDraft else { return false }
        return sourceEditor.isEditing ? sourceEditor.session.documentID == id && sourceEditor.canInsertAttachment : sourceEditor.canBeginEditing
    }

    func presentTagPicker(for id: DocumentID) {
        guard canPresentWorkspaceSheet, itemReaderWindow?.attachedSheet == nil else { return }
        tagRequest = NoteTagRequest(id, in: self)
    }
}
