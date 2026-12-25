import NeonInkCore
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

enum LibraryCreationMessage {
    static let maxComponentBytes = 255

    static func forbiddenCharactersMessage(in value: String) -> String? {
        let scalars = value.unicodeScalars
        let hasSlashOrColon = scalars.contains("/") || scalars.contains(":")
        let hasBackslash = scalars.contains("\\")
        if hasSlashOrColon && hasBackslash {
            return "Leave out slashes, backslashes, and colons."
        }
        if hasSlashOrColon {
            return "Leave out slashes and colons."
        }
        if hasBackslash {
            return "Leave out backslashes."
        }
        return nil
    }

    static func isParentPathLengthError(reason: String, name: String, directory: String, kind: LibraryCreation) -> Bool {
        guard !directory.isEmpty else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let leaf = kind == .note ? NoteBuffer.filename(trimmed) : trimmed
        guard leaf.utf8.count <= maxComponentBytes else { return false }
        return reason == "Path component exceeds maximum byte length."
            || reason == "Path exceeds maximum length."
            || reason == "Path exceeds maximum directory depth."
    }

    static func invalidPath(reason: String, name: String, directory: String, kind: LibraryCreation) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return kind == .folder ? "Enter a folder name." : "Type a name or choose Use First Line."
        }
        if let forbidden = forbiddenCharactersMessage(in: trimmed) {
            return forbidden
        }
        if reason == "Path must use forward slashes only." {
            return "Leave out backslashes."
        }
        if reason == "Enter one name without / or :." {
            return "Leave out slashes and colons."
        }
        let leaf = kind == .note ? NoteBuffer.filename(trimmed) : trimmed
        if leaf.utf8.count > maxComponentBytes {
            return kind == .folder
                ? "That name is too long. Try a shorter one."
                : "That file name is too long. Try a shorter one."
        }
        if isParentPathLengthError(reason: reason, name: name, directory: directory, kind: kind) {
            return kind == .folder
                ? "This folder path is too long. Cancel, then create the folder closer to the top of the library."
                : "This folder path is too long. Choose a folder closer to the top of the library."
        }
        if reason == "Path component exceeds maximum byte length."
            || reason == "Path exceeds maximum length."
            || reason == "Path exceeds maximum directory depth." {
            return kind == .folder
                ? "That name is too long. Try a shorter one."
                : "That file name is too long. Try a shorter one."
        }
        if reason == "Path must not contain '.' or '..' segments." || trimmed == "." || trimmed == ".." {
            return kind == .folder ? "Choose a different folder name." : "Choose a different file name."
        }
        if reason == "Path must not contain control characters or NUL bytes." {
            return kind == .folder
                ? "That name has unsupported characters. Try another name."
                : "That file name has unsupported characters. Try another name."
        }
        return kind == .folder
            ? "That folder name isn’t valid. Try another name."
            : "That file name isn’t valid. Try another name."
    }

    enum ExclusionCause: Equatable {
        case leadingDot
        case skippedFolder
        case skippedName
    }

    static func exclusionCause(
        name: String,
        directory: String,
        library: LibraryRecord,
        kind: LibraryCreation
    ) -> ExclusionCause {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let leaf = kind == .note ? NoteBuffer.filename(trimmed) : trimmed
        if leaf.unicodeScalars.first == "." {
            return .leadingDot
        }
        if isDirectorySkipped(directory, in: library) {
            return .skippedFolder
        }
        return .skippedName
    }

    static func excludedPath(
        name: String,
        directory: String,
        library: LibraryRecord,
        kind: LibraryCreation
    ) -> (cause: ExclusionCause, message: String) {
        let cause = exclusionCause(name: name, directory: directory, library: library, kind: kind)
        switch cause {
        case .leadingDot:
            return (cause, "Leave off the period at the start.")
        case .skippedFolder:
            return (cause, "Neon Ink skips this folder. Choose another one.")
        case .skippedName:
            let message = kind == .folder
                ? "Neon Ink skips folders with this name. Try another name."
                : "Neon Ink skips files with this name. Try another name."
            return (cause, message)
        }
    }

    private static func isDirectorySkipped(_ directory: String, in library: LibraryRecord) -> Bool {
        guard !directory.isEmpty else { return false }
        let components = directory.unicodeScalars.split(separator: "/").map(String.init)
        if components.contains(where: { $0.unicodeScalars.first == "." || isPackageComponent($0) }) {
            return true
        }
        var currentURL = library.rootURL
        for component in components {
            currentURL = currentURL.appendingPathComponent(component, isDirectory: true)
            if (try? currentURL.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true {
                return true
            }
        }
        let draft = LibraryExclusionsDraft(patterns: library.exclusions)
        let probePath = directory + "/neonink-probe-check"
        if draft.excludes(relativePath: directory) || draft.excludes(relativePath: probePath) {
            return true
        }
        let isCaseSensitive = (try? library.rootURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        if !isCaseSensitive {
            let lowerDraft = LibraryExclusionsDraft(patterns: library.exclusions.map { $0.lowercased() })
            if lowerDraft.excludes(relativePath: directory.lowercased())
                || lowerDraft.excludes(relativePath: probePath.lowercased()) {
                return true
            }
        }
        return false
    }

    private static func isPackageComponent(_ component: String) -> Bool {
        let ext = (component as NSString).pathExtension
        guard !ext.isEmpty else { return false }
        return UTType(filenameExtension: ext, conformingTo: .package).map { !$0.isDynamic } ?? false
    }
}

/// A write prepared on the main actor can be revoked while it waits for disk
/// access. The worker checks the captured root again just before publishing.
final class LibraryCreationPermit: Sendable {
    let library: LibraryRecord
    private let revoked = Mutex(false)

    init(_ library: LibraryRecord) {
        self.library = library
    }

    var isRevoked: Bool { revoked.withLock { $0 } }

    func revoke() {
        revoked.withLock { $0 = true }
    }

    func authorize() throws -> LibraryRecord {
        guard !isRevoked else { throw DocumentWriteError.libraryUnavailable(libraryID: library.id) }
        return library
    }
}

@MainActor @Observable
final class FolderCreationDraft: Identifiable {
    let id = UUID()
    let directory: String
    let permit: LibraryCreationPermit
    var library: LibraryRecord { permit.library }
    var name = "New Folder" {
        didSet {
            if name != oldValue, !permit.isRevoked { error = folderNameError }
        }
    }

    var folderNameError: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a folder name." }
        if let forbidden = LibraryCreationMessage.forbiddenCharactersMessage(in: name) { return forbidden }
        if trimmed == "." || trimmed == ".." { return "Choose a different folder name." }
        if trimmed.unicodeScalars.first == "." { return "Leave off the period at the start." }
        if trimmed.utf8.count > LibraryCreationMessage.maxComponentBytes {
            return "That name is too long. Try a shorter one."
        }
        return nil
    }

    var error: String?
    var submitting = false

    init(library: LibraryRecord, directory: String) {
        permit = LibraryCreationPermit(library)
        self.directory = directory
    }

    func validate(_ libraries: [LibraryRecord]) {
        guard let current = libraries.first(where: { $0.id == library.id }),
              current.rootIdentity == library.rootIdentity, current.rootPath == library.rootPath,
              current.exclusions == library.exclusions else {
            permit.revoke()
            error = "This library changed. Cancel, then choose New Folder again where you want it."
            return
        }
    }
}

extension AppStore {
    var creationLibraries: [LibraryRecord] {
        libraries.filter { !offlineLibraryIDs.contains($0.id) && $0.rootIdentity != nil }
    }

    var canBeginCreation: Bool {
        let id = documentScope.libraryID
        return creationLibraries.contains { id == nil || $0.id == id }
    }

    func beginCreation(_ kind: LibraryCreation, at destination: SidebarSelection? = nil) {
        guard creation == nil, !organizingItem else { return }
        if kind == .note {
            beginNote(at: destination)
            return
        }
        let selection = destination ?? documentScope
        if selection.libraryID == nil, libraries.count > 1 {
            choosingFolderParent = true
            return
        }
        let choices = creationLibraries
        guard let library = choices.first(where: { selection.libraryID == nil || $0.id == selection.libraryID }) else { return }
        // A late first scan must not move focus from the name field into the list filter.
        focusFirstResultIn = nil
        invalidateItemFocus()
        isDistractionFree = false
        let draft = FolderCreationDraft(library: library, directory: selection.folderPath ?? "")
        if let snapshot = latestSnapshotsByLibrary[library.id] {
            let base = draft.name
            var number = 2
            let prefix = draft.directory.isEmpty ? "" : draft.directory + "/"
            while true {
                let path = prefix + draft.name
                if !snapshot.folders.contains(path), snapshot.documents[DocumentID(libraryID: library.id, relativePath: path)] == nil { break }
                draft.name = "\(base) \(number)"
                number += 1
            }
        }
        expandDestination(libraryID: library.id, directory: draft.directory)
        creation = draft
        noteDrafts.active?.editingPath = false
    }

    func cancelFolderCreation() {
        guard let creation, !creation.submitting else { return }
        self.creation = nil
        noteDrafts.active?.focus()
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
        if let error = draft.folderNameError {
            draft.error = error
            return
        }
        draft.submitting = true
        defer { draft.submitting = false }
        let library = draft.library
        let directory = draft.directory
        let permit = draft.permit
        do {
            let path = try await Task.detached(priority: .userInitiated) { [name = draft.name, stateURL = persistence.fileURL] in
                try LibraryCreation.folder.create(name: name, in: directory, library: library, stateURL: stateURL) {
                    try permit.authorize()
                }
            }.value
            creation = nil
            guard !permit.isRevoked else { return }
            expandDestination(libraryID: library.id, directory: directory)
            if let note = noteDrafts.active {
                let id = DocumentID(libraryID: library.id, relativePath: path)
                itemFeedback.pendingHighlight = LibraryTarget(id: id, folder: true)
                note.focus()
            } else {
                listFilterQuery = ""
                selectSidebar(.folder(libraryID: library.id, relativePath: path))
                itemFeedback.pendingFolderSelection = DocumentID(libraryID: library.id, relativePath: path)
            }
            // A watcher may already have indexed the new folder, in which
            // case the redundant scan below won't deliver another snapshot.
            finishItemFeedback(library.id)
            scanLibrary(id: library.id, forceFullHash: false)
        } catch DocumentWriteError.conflict, DocumentWriteError.ioFailure(_, EEXIST), DocumentWriteError.invalidFileType {
            draft.error = "That name is taken. Choose another name."
        } catch DocumentWriteError.invalidPath(let reason) {
            draft.error = LibraryCreationMessage.invalidPath(reason: reason, name: draft.name, directory: directory, kind: .folder)
        } catch DocumentWriteError.excludedPath {
            draft.error = LibraryCreationMessage.excludedPath(name: draft.name, directory: directory, library: library, kind: .folder).message
        } catch DocumentWriteError.libraryUnavailable, DocumentWriteError.rootIdentityChanged {
            draft.error = "This library changed. Cancel, then choose New Folder again where you want it."
        } catch {
            draft.error = "We couldn’t create this folder. Check that you can add files here in Finder."
        }
    }
}
