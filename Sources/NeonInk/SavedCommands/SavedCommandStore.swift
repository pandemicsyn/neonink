import AppKit
import NeonInkCore
import Observation

struct SavedCommandError: LocalizedError {
    let message: String
    /// The saved list needs a fresh read before another change.
    let needsReload: Bool

    init(_ message: String, needsReload: Bool = false) {
        self.message = message
        self.needsReload = needsReload
    }

    var errorDescription: String? { message }
}

extension SavedCommand {
    fileprivate var nameKey: String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Built-in prompts can grow between versions and push an older command past
    /// the limit. Keep it editable, but check this before running it.
    var runIssue: String? {
        guard let modelInstruction, modelInstruction.utf8.count > 4000 else { return nil }
        return "These instructions are too long to send. Shorten them first."
    }

    func validated(against commands: [Self], allowingRunIssue: Bool = false) throws -> Self {
        var value = self
        // A fresh transcript has no source note to link back to.
        if input == .dictation { value.includeSource = false }
        if input == .question {
            guard instructions.utf8.count <= 3000 else {
                throw SavedCommandError("Shorten the instructions to leave room for a new question.")
            }
            guard !includeDate, tag.isEmpty, !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SavedCommandError("Write instructions for a fresh question. Leave out the date and tag.")
            }
            switch destination {
            case .chosen, .ask: break
            default: throw SavedCommandError("Choose an existing note or ask each time.")
            }
        } else {
            value.choosePhoto = nil
        }
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        // Save a rewrite word for word, including its line breaks.
        value.instructions = format == .rewrite && !trimmed.isEmpty ? instructions : trimmed
        if let normalized = MarkdownMetadata.validTag(tag) { value.tag = normalized }
        guard !value.name.isEmpty else { throw SavedCommandError("Give the command a name.") }
        guard value.name.count <= 80, value.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SavedCommandError("Use a single line of up to 80 characters for the name.")
        }
        let key = value.nameKey
        guard !commands.contains(where: { $0.id != id && $0.nameKey == key }) else {
            throw SavedCommandError("A command already has this name. Choose another name.")
        }
        if let shortcut, let other = commands.first(where: { $0.id != id && $0.shortcut == shortcut }) {
            throw SavedCommandError("“\(other.name)” uses \(shortcut.label). Choose another shortcut.")
        }
        guard input.formats.contains(format), format.requiresModel || value.instructions.isEmpty else {
            throw SavedCommandError("Choose a format that works with this input.")
        }
        guard !instructions.contains("\0") else {
            throw SavedCommandError("Remove the hidden characters from the instructions.")
        }
        if !allowingRunIssue, let issue = value.runIssue { throw SavedCommandError(issue) }
        guard tag.isEmpty || MarkdownMetadata.validTag(tag) != nil else {
            throw SavedCommandError("Enter one tag, such as research or projects/travel.")
        }
        guard input.producesText || (!includeSource && !includeDate && tag.isEmpty && destination == .privateDraft) else {
            throw SavedCommandError("Leave the destination and extras off for reading and feedback.")
        }
        guard !reading.themeID.isEmpty, reading.themeID.utf8.count <= 256 else {
            throw SavedCommandError("Choose a reading theme.")
        }
        guard ReadingTypographySettings.fontSizeRange.contains(reading.fontSize) else {
            throw SavedCommandError("Choose a text size between 13 and 24 points.")
        }
        if case .chosen(let document, let root, let fileNumber) = destination {
            let path = document.relativePath
            guard root.fileNumber != 0, fileNumber != 0, !path.contains("\0"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  DocumentFormat.from(fileExtension: (path as NSString).pathExtension) == .markdown else {
                throw SavedCommandError("Choose a Markdown note in a library.")
            }
        }
        return value
    }
}

@MainActor
@Observable
final class SavedCommandStore {
    private struct Archive: Encodable {
        let version: Int
        let commands: [SavedCommand]
    }

    private struct Header: Decodable { let version: Int }

    private struct Contents: Decodable {
        struct Entry: Decodable {
            let command: SavedCommand?

            init(from decoder: Decoder) {
                command = try? SavedCommand(from: decoder).validated(against: [], allowingRunIssue: true)
            }
        }

        let commands: [Entry]

        /// Never guess which command should own a conflicting name, ID or shortcut.
        var unambiguous: [SavedCommand] {
            let values = commands.compactMap(\.command)
            let ids = Dictionary(grouping: values, by: \.id)
            let names = Dictionary(grouping: values, by: \.nameKey)
            let keys = Dictionary(grouping: values.compactMap(\.shortcut), by: { $0 })
            return values.filter { command in
                ids[command.id]?.count == 1 && names[command.nameKey]?.count == 1 &&
                    (command.shortcut.map { keys[$0]?.count == 1 } ?? true)
            }
        }
    }

    private let fileURL: URL
    @ObservationIgnored private var snapshot: Data?
    private(set) var commands: [SavedCommand] = []
    private(set) var loadError: String?

    init(stateURL: URL) {
        fileURL = stateURL.deletingLastPathComponent().appendingPathComponent("saved-commands.json")
        reload()
    }

    private func read() throws -> Data? {
        do { return try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    func reload() {
        let unreadable = "We couldn’t read your saved commands. Check saved-commands.json or restore it from a backup."
        do {
            let data = try read()
            var loaded: [SavedCommand] = []
            var warning: String?
            if let data {
                // Dispatch by version before decoding any steps. Never rewrite an
                // unknown schema or silently drop just the unrecognized commands.
                let decoder = JSONDecoder()
                guard try decoder.decode(Header.self, from: data).version == 1 else {
                    throw SavedCommandError("This version of Neon Ink can’t read these commands. Check for an app update.")
                }
                let contents = try decoder.decode(Contents.self, from: data)
                loaded = contents.unambiguous
                if loaded.count != contents.commands.count {
                    warning = loaded.isEmpty ? unreadable
                        : "Some commands couldn’t be read or have conflicts. You can run the ones shown. To edit commands, repair saved-commands.json or restore it from a backup, then choose Reload."
                }
            }
            snapshot = data
            commands = loaded
            loadError = warning
        } catch {
            commands = []
            loadError = (error as? SavedCommandError)?.message ?? unreadable
        }
    }

    func command(for event: NSEvent) -> SavedCommand? {
        guard let shortcut = SavedCommandShortcut(event: event) else { return nil }
        return commands.first { $0.shortcut == shortcut }
    }

    @discardableResult
    func save(_ command: SavedCommand) throws -> SavedCommand {
        let value = try command.validated(against: commands)
        var next = commands
        if let index = next.firstIndex(where: { $0.id == value.id }) {
            next[index] = value
        } else {
            next.append(value)
        }
        try commit(next)
        return value
    }

    /// Save an editor's draft only over the version it started from. An
    /// unchanged destination can wait for its library, but a run can't.
    @discardableResult
    func save(_ draft: SavedCommand, replacing original: SavedCommand?, savedDestination: SavedCommandDestination?,
              running: Bool, destinationMatches: (SavedCommandDestination) -> Bool) throws -> SavedCommand {
        if let loadError { throw SavedCommandError(loadError, needsReload: true) }
        let latest = commands.first { $0.id == draft.id }
        guard latest == original else {
            throw SavedCommandError(latest == nil
                ? "This command was deleted while you were editing. Reload to keep your edits and decide what to do."
                : "This command changed while you were editing. Reload to keep your edits and decide what to do.", needsReload: true)
        }
        if running || draft.destination != savedDestination, !destinationMatches(draft.destination) {
            throw SavedCommandError(running && draft.destination == savedDestination
                ? "The destination is unavailable or has changed. Save the command for later or choose another note."
                : "The destination is unavailable or has changed. Choose the note again.")
        }
        return try save(draft)
    }

    func delete(id: UUID) throws {
        guard commands.contains(where: { $0.id == id }) else { throw SavedCommandError("This command is no longer available.") }
        try commit(commands.filter { $0.id != id })
    }

    @discardableResult
    func duplicate(id: UUID) throws -> SavedCommand {
        guard var copy = commands.first(where: { $0.id == id }) else {
            throw SavedCommandError("This command is no longer available.")
        }
        copy.id = UUID()
        copy.shortcut = nil
        let original = copy.name
        var number = 1
        repeat {
            let suffix = number == 1 ? " copy" : " copy \(number)"
            copy.name = original.prefix(80 - suffix.count) + suffix
            number += 1
        } while commands.contains(where: { $0.nameKey == copy.nameKey })
        return try save(copy)
    }

    /// Replace one destination everywhere it is used, in a single atomic write.
    func replaceDestinations(_ replacements: [SavedCommandDestination: SavedCommandDestination]) throws {
        var next = commands
        for index in next.indices {
            if let updated = replacements[next[index].destination] { next[index].destination = updated }
        }
        guard next != commands else { return }
        try commit(next)
    }

    private func commit(_ next: [SavedCommand]) throws {
        if let loadError { throw SavedCommandError(loadError, needsReload: true) }
        guard try read() == snapshot else {
            throw SavedCommandError("Your saved commands changed somewhere else. Choose Reload, then try again.", needsReload: true)
        }
        let data = try JSONEncoder().encode(Archive(version: 1, commands: next))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        snapshot = data
        commands = next
    }
}
