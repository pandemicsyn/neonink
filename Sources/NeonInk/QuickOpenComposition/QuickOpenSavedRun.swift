import Foundation
import NeonInkCore
import NeonInkKit

/// The note a command names, pinned before anything is transformed. If it
/// moves or changes, explain that and wait. Never pick another note.
@MainActor struct QuickOpenChosenNote {
    let id: DocumentID
    let note: CommandDestination?
    let issue: String?

    var writable: Bool { note?.writable == true }

    static func pin(_ rule: SavedCommandDestination, in store: AppStore) async throws -> Self? {
        guard case let .chosen(id, root, number) = rule else { return nil }
        let unavailable = "\(id.fileName) moved, changed or isn’t available. Check the file, choose another destination or edit the command to pick the note again."
        guard store.matchesSavedDestination(rule) else { return Self(id: id, note: nil, issue: unavailable) }
        do {
            let note = try await CommandDestination.preview(id, in: store)
            try Task.checkCancellation()
            guard let registered = note.library.rootIdentity, root.matches(registered), note.identity.fileNumber == number,
                  store.matchesSavedDestination(rule) else { return Self(id: id, note: nil, issue: unavailable) }
            let problem: CommandDestination.Failure? = note.hasDraft ? .draft : note.writable ? nil : .readOnly
            return Self(id: id, note: note, issue: problem?.localizedDescription)
        } catch {
            try Task.checkCancellation()
            return Self(id: id, note: nil, issue: error.localizedDescription)
        }
    }

    /// An editor can save over an identical external replacement. Only the
    /// command store's receipt proves the writer replaced the pinned file.
    func matches(_ command: SavedCommand, in store: AppStore) -> Bool {
        guard case let .chosen(target, root, number) = command.destination, let note,
              target.libraryID == id.libraryID, target.relativePath.utf8.elementsEqual(id.relativePath.utf8),
              number == note.identity.fileNumber,
              let registered = note.library.rootIdentity, root.matches(registered) else { return false }
        if store.matchesSavedDestination(command.destination) { return true }
        guard note.selection?.matches(store) == true,
              let current = store.sourceEditor.session.editingFileIdentity, current != note.identity,
              current.systemNumber == note.identity.systemNumber,
              let updated = store.savedCommands.commands.first(where: { $0.id == command.id }),
              case let .chosen(pinned, pinnedRoot, pinnedNumber) = updated.destination,
              pinned.libraryID == id.libraryID, pinned.relativePath.utf8.elementsEqual(id.relativePath.utf8),
              pinnedRoot == root, pinnedNumber == current.fileNumber else { return false }
        return note.matchesDisk(in: store)
    }
}

/// Adding to another note closes the source editor. This saved copy of its
/// revision can still be checked after that navigation.
@MainActor struct QuickOpenSourcePin {
    let id: DocumentID
    let library: LibraryRecord
    let revision: String
    let identity: FilesystemIdentity

    func matches(_ store: AppStore) -> Bool {
        guard DocumentDownload.matches(library, store.library(for: id.libraryID)),
              !store.offlineLibraryIDs.contains(id.libraryID) else { return false }
        return (try? ICloudDrive.withoutMaterializing {
            let info = ICloudDrive.current.metadata(in: library, relativePath: id.relativePath)
            guard info.isLocal, !info.needsDownload else { return false }
            let saved = try HumanMarkdownReadService.read(library: library, path: id.relativePath,
                                                          maxBytes: DocumentLoader.defaultMaxRenderBytes, stateURL: store.persistence.fileURL)
            return saved.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8) &&
                saved.filesystemIdentity == identity && saved.revision == revision
        }) ?? false
    }
}

extension SavedCommand {
    /// Only a fresh preview may adopt a replacement the store has followed.
    /// Keep the route's settings and never follow a command edit to another note.
    @MainActor func refreshingPin(in store: AppStore) -> Self {
        guard case let .chosen(id, root, number) = destination,
              let saved = store.savedCommands.commands.first(where: { $0.id == self.id }),
              case let .chosen(updated, updatedRoot, updatedNumber) = saved.destination,
              updated.libraryID == id.libraryID, updated.relativePath.utf8.elementsEqual(id.relativePath.utf8),
              root.matches(updatedRoot), updatedNumber != number,
              store.matchesSavedDestination(saved.destination) else { return self }
        var copy = self
        copy.destination = .chosen(id, root: root, fileNumber: updatedNumber)
        return copy
    }

    enum RunFailure: LocalizedError {
        case unreadable, noTasks, empty

        var errorDescription: String? {
            switch self {
            case .unreadable: "We couldn’t read the tasks in this text. Check its Markdown, then try again."
            case .noTasks: "There are no open tasks in this text."
            case .empty: "There’s no text to use. Try another passage."
            }
        }
    }

    /// Lists, headings and extras need their own lines when replacing text.
    var needsWholeLines: Bool {
        (format != .original && format != .rewrite) || includeSource || includeDate || !tag.isEmpty
    }

    /// Parsing a long note must not hold up the window.
    @concurrent func runLocally(text: String, checklistText: String) async throws -> String {
        // Keep indentation and paragraph boundaries until the user chooses
        // between an in-place edit and a standalone list.
        if format == .checklist, self.input == .selection {
            let list = QuickOpenChecklist.render(checklistText)
            guard !list.isEmpty else { throw RunFailure.empty }
            return list
        }
        let input = switch format {
        case .checklist, .openTasks: checklistText
        // Triple-clicking includes a line break. Don't quote it as an empty line.
        case .quote: text.trimmingCharacters(in: .newlines)
        default: text
        }
        guard let result = localResult(input) else { throw RunFailure.unreadable }
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw format == .openTasks ? RunFailure.noTasks : RunFailure.empty
        }
        return result
    }

    /// Settings from a one-off run. The caller has no way to pass in the
    /// source text, transcript, answer, library access or service.
    static func recipe(from format: QuickOpenFormat, instruction: String, dictated: Bool, destination: QuickOpenOutput) -> Self {
        var saved: SavedCommandFormat = switch format {
        case .original: .original
        case .checklist: .checklist
        case .meeting: .meeting
        case .rewrite: .rewrite
        }
        var custom = ""
        if format.needsModel, instruction != saved.prompt {
            // Only a rewrite uses custom instructions in place of its default.
            saved = .rewrite
            custom = instruction
        }
        let rule: SavedCommandDestination = switch destination {
        case .current: .current
        case .newNote: .newNote
        case .privateDraft: .privateDraft
        case .clipboard: .clipboard
        case .replace, .chosen, .undecided: .ask
        }
        return Self(input: dictated ? .dictation : .selection, format: saved, instructions: custom, destination: rule)
    }
}
