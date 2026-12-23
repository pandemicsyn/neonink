import NeonInkCore
import SwiftUI
import Synchronization

@MainActor @Observable
final class LibraryCreationDraft: Identifiable {
    let id = UUID()
    let kind: LibraryCreation
    let directory: String
    let chooseLibrary: Bool
    var library: LibraryRecord
    var name: String {
        didSet {
            if kind == .folder, name != oldValue, !revoked.withLock({ $0 }) {
                error = folderNameError
            }
        }
    }

    var folderNameError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a folder name." }
        if name.unicodeScalars.contains("/") || name.unicodeScalars.contains(":") { return "Choose a name without / or :." }
        return nil
    }

    var error: String?
    var submitting = false
    let revoked = Mutex(false)

    init(kind: LibraryCreation, library: LibraryRecord, directory: String, chooseLibrary: Bool) {
        self.kind = kind
        self.library = library
        self.directory = directory
        self.chooseLibrary = chooseLibrary
        name = kind == .note ? "Untitled" : "New Folder"
    }

    func validate(_ libraries: [LibraryRecord]) {
        guard let current = libraries.first(where: { $0.id == library.id }),
              current.rootIdentity == library.rootIdentity, current.rootPath == library.rootPath,
              current.exclusions == library.exclusions else {
            revoked.withLock { $0 = true }
            error = "Library changed. Cancel and choose a destination again."
            return
        }
    }

    nonisolated func authorize(_ record: LibraryRecord) throws -> LibraryRecord {
        guard !revoked.withLock({ $0 }) else { throw DocumentWriteError.libraryUnavailable(libraryID: record.id) }
        return record
    }
}

extension AppStore {
    var creationLibraries: [LibraryRecord] {
        libraries.filter { !offlineLibraryIDs.contains($0.id) && $0.rootIdentity != nil }
    }

    var canBeginCreation: Bool {
        creationLibraries.contains { selectedSidebar.libraryID == nil || $0.id == selectedSidebar.libraryID }
    }

    func beginCreation(_ kind: LibraryCreation, at destination: SidebarSelection? = nil) {
        guard creation == nil, !organizingItem else { return }
        let selection = destination ?? selectedSidebar
        if kind == .folder, selection.libraryID == nil, libraries.count > 1 {
            choosingFolderParent = true
            return
        }
        let choices = creationLibraries
        guard let library = choices.first(where: { selection.libraryID == nil || $0.id == selection.libraryID }) else { return }
        // A late first scan must not move focus from the name field into the list filter.
        focusFirstResultIn = nil
        focusedLibraryItem = nil
        isDistractionFree = false
        let draft = LibraryCreationDraft(kind: kind, library: library, directory: selection.folderPath ?? "",
                                         chooseLibrary: selection.libraryID == nil && choices.count > 1)
        if let snapshot = latestSnapshotsByLibrary[library.id] {
            let base = draft.name
            var number = 2
            let prefix = draft.directory.isEmpty ? "" : draft.directory + "/"
            while true {
                let path = prefix + draft.name + (kind == .note ? ".md" : "")
                if !snapshot.folders.contains(path), snapshot.documents[DocumentID(libraryID: library.id, relativePath: path)] == nil { break }
                draft.name = "\(base) \(number)"
                number += 1
            }
        }
        if kind == .folder {
            expandDestination(libraryID: library.id, directory: draft.directory)
        }
        creation = draft
    }

    func expandDestination(libraryID: UUID, directory: String) {
        expandedLibraryIDs.insert(libraryID)
        var prefix = ""
        for part in directory.unicodeScalars.split(separator: "/") {
            prefix += (prefix.isEmpty ? "" : "/") + String(part)
            expandedFolderIDs.insert("\(libraryID.uuidString)::\(prefix)")
        }
    }

    func submitCreation() async {
        guard let draft = creation, !draft.submitting else { return }
        if draft.kind == .folder, let error = draft.folderNameError {
            draft.error = error
            return
        }
        draft.submitting = true
        defer { draft.submitting = false }
        let library = draft.library
        let directory = draft.directory
        let kind = draft.kind
        do {
            let path = try await Task.detached(priority: .userInitiated) { [name = draft.name, stateURL = persistence.fileURL] in
                try kind.create(name: name, in: directory, library: library, stateURL: stateURL) {
                    try draft.authorize(library)
                }
            }.value
            creation = nil
            guard (try? draft.authorize(library)) != nil else { return }
            expandDestination(libraryID: library.id, directory: directory)
            listFilterQuery = ""
            let folder = kind == .folder ? path : directory
            selectSidebar(folder.isEmpty ? .library(library.id) : .folder(libraryID: library.id, relativePath: folder))
            scanLibrary(id: library.id, forceFullHash: false)
            if kind == .note {
                let id = DocumentID(libraryID: library.id, relativePath: path)
                closeFind()
                sourceEditor.newNoteFocus = id
                openDocument(id)
            }
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.error = "That name is taken. Choose another name."
        } catch DocumentWriteError.invalidPath(let reason) {
            draft.error = reason
        } catch DocumentWriteError.excludedPath {
            draft.error = "Choose a name outside hidden folders, packages and library exclusions."
        } catch {
            draft.error = "Couldn’t create here. Check the folder and your write access."
        }
    }
}
