import Foundation
import NeonInkCore

struct BearProblemNotice: Equatable, Sendable {
    let message: String
    let details: [String]
    let highlightSaveIn: Bool
    let stageLocation: BearImport.StageLocation?

    init(
        message: String,
        details: [String] = [],
        highlightSaveIn: Bool = false,
        stageLocation: BearImport.StageLocation? = nil
    ) {
        self.message = message
        self.details = details
        self.highlightSaveIn = highlightSaveIn
        self.stageLocation = stageLocation
    }
}

enum BearImportCopy {
    static let reassurance = "Convert notes to Markdown in a new folder. Your originals stay untouched."
    static let attachmentTip = "For Markdown with attachments, choose the whole export folder. You can also open a Bear backup (.bear2bk), a TextBundle or a Markdown file."
    static let privacyNotice = "Importing won’t share your library with agents or add requests to your Inbox."
    static let previewNotice = "We’ll import the version you previewed. If you’ve changed the export, go back and preview it again."
    static let recordMissingDescription = "Your notes are ready. We couldn’t save the list matching Bear notes to their new files."
    static let recordRetryNote = "This won’t import your notes again."
    static let recordRetryProblem = "Check free space and permissions for Neon Ink’s app data, then try again."

    static func pickerLabel(selectSource: Bool) -> String {
        selectSource ? "Import from" : "Save in"
    }

    static func pickerPlaceholder(selectSource: Bool) -> String {
        selectSource ? "Bear backup or export" : "Folder for your copies"
    }

    static func pickerButtonTitle(selectSource: Bool) -> String {
        selectSource ? "Choose Export…" : "Choose Folder…"
    }

    static func pickerPanelMessage(selectSource: Bool) -> String {
        selectSource ? "Choose a Bear backup (.bear2bk), TextBundle, Markdown file or export folder." : "Choose where to save the copies."
    }

    static func pickerAccessibilityLabel(selectSource: Bool) -> String {
        selectSource ? "Choose a Bear backup or export" : "Choose where to save the copies"
    }

    static func pickerAccessibilityValue(for url: URL?) -> String {
        url?.lastPathComponent ?? ""
    }

    static func actionTitle(hasImportedLibrary: Bool, hasPendingRegistration: Bool) -> String {
        if hasImportedLibrary { return "Try Again" }
        return hasPendingRegistration ? "Retry Adding Library" : "Import"
    }
}

struct BearConversionPlan: Sendable {
    struct Item: Identifiable, Sendable {
        let id: String
        let name: String
        let children: [Item]?

        static func tree(_ paths: [[String]], prefix: String = "") -> [Item] {
            Dictionary(grouping: paths, by: { $0[0] }).map { name, group in
                let path = prefix + name
                let children = group[0].count == 1 ? nil : tree(group.map { Array($0.dropFirst()) }, prefix: path + "/")
                return Item(id: path, name: name, children: children)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    struct WarningItem: Identifiable, Equatable, Sendable {
        let id: Int
        let message: String
        let details: [String]
    }

    let source: URL
    let skipped: String?
    let emptySelectionMessage: String
    let snapshot: BearImport.Preview
    let items: [Item]
    let warnings: [WarningItem]
    let noteCount: Int
    let attachmentCount: Int

    var summary: String {
        let notesText = "\(noteCount) \(noteCount == 1 ? "note" : "notes")"
        guard attachmentCount > 0 else { return notesText }
        return "\(notesText) · \(attachmentCount) \(attachmentCount == 1 ? "attachment" : "attachments")"
    }

    enum Problem: LocalizedError, Equatable, Sendable {
        case overlap
        case invalidName(BearImport.FolderNameIssue)
        case registration(URL, FilesystemIdentity)
        case cleanup(BearImport.StageLocation)

        var errorDescription: String? {
            BearConversionPlan.notice(for: self).message
        }
    }

    private static let exportLimitsDetail = "Limits: up to 20,000 entries, 256 MiB total and 64 MiB per file."
    private static let folderNameRulesDetail = "Folder names can be up to 255 UTF-8 bytes and can’t start with a period or contain slashes, colons or control characters."

    private static func validate(_ destination: URL, libraries: [LibraryRecord]) throws {
        guard !libraries.isEmpty else { return }
        // The new leaf doesn't exist yet. Check ancestors by identity as well
        // as path so a moved library or alternate casing can't expose the copy.
        var roots = Set(libraries.compactMap { $0.rootIdentity?.filesystemIdentity })
        roots.formUnion(libraries.compactMap { LibraryFileSystem.filesystemIdentity(of: $0.rootURL) })
        var ancestor = destination
        while ancestor.pathComponents.count > 1 {
            ancestor.deleteLastPathComponent()
            if let id = LibraryFileSystem.filesystemIdentity(of: ancestor), roots.contains(id) {
                throw Problem.overlap
            }
        }
        guard LibraryFileSystem.detectOverlap(candidateURL: destination, existingLibraries: libraries) == nil else {
            throw Problem.overlap
        }
    }

    @concurrent static func prepare(source: URL, parent: URL, name: String, archived: Bool, trashed: Bool,
                                    libraries: [LibraryRecord]) async throws -> Self {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = BearImport.folderNameIssue(name) { throw Problem.invalidName(issue) }
        let destination = parent.appending(path: name, directoryHint: .isDirectory)
        try validate(destination, libraries: libraries)
        let snapshot = try BearImport.previewDetailed(source: source, destination: destination,
                                                      includeArchived: archived, includeTrashed: trashed)
        try Task.checkCancellation()
        let paths = snapshot.paths
        let count = snapshot.notes.count(where: { $0.outputPath != nil })
        var warningEntries = snapshot.notes.filter(\.locked).map { note in
            (message: "Locked · Unlock in Bear and export again — \(note.sourcePath)", details: [String]())
        }
        warningEntries += snapshot.detailedWarnings.compactMap(formatWarning)
        let warnings = warningEntries.enumerated().map { index, entry in
            WarningItem(id: index, message: entry.message, details: entry.details)
        }
        let locked = snapshot.notes.count(where: \.locked)
        let skippedTrash = snapshot.notes.count { !$0.locked && $0.trashed && !trashed }
        let skippedArchive = snapshot.notes.count - count - locked - skippedTrash
        let skipped = formatSkipped(archived: skippedArchive, trashed: skippedTrash, locked: locked)
        let canIncludeArchived = snapshot.notes.contains { !$0.locked && $0.archived && !archived }
        let canIncludeTrashed = snapshot.notes.contains { !$0.locked && $0.trashed && !trashed }
        let emptySelectionMessage = formatEmptySelection(
            canIncludeArchived: canIncludeArchived,
            canIncludeTrashed: canIncludeTrashed,
            lockedCount: locked
        )
        return Self(
            source: source,
            skipped: skipped,
            emptySelectionMessage: emptySelectionMessage,
            snapshot: snapshot,
            items: Item.tree(paths.map(LibraryFileSystem.pathComponents)),
            warnings: warnings,
            noteCount: count,
            attachmentCount: paths.count - count
        )
    }

    private static func formatSkipped(archived: Int, trashed: Int, locked: Int) -> String? {
        var parts = [String]()
        if archived > 0 { parts.append("\(archived) archived") }
        if trashed > 0 { parts.append("\(trashed) trashed") }
        if locked > 0 { parts.append("\(locked) locked") }
        guard !parts.isEmpty else { return nil }
        return "Skipped " + parts.joined(separator: " · ")
    }

    private static func formatEmptySelection(
        canIncludeArchived: Bool,
        canIncludeTrashed: Bool,
        lockedCount: Int
    ) -> String {
        switch (canIncludeArchived, canIncludeTrashed) {
        case (true, true):
            return "Go back to include archived notes or notes in the Trash, or choose a different export."
        case (true, false):
            return "Go back to include archived notes, or choose a different export."
        case (false, true):
            return "Go back to include notes in the Trash, or choose a different export."
        case (false, false):
            if lockedCount > 0 {
                let target = lockedCount == 1 ? "this note" : "these notes"
                return "Unlock \(target) in Bear and export again, or choose a different export."
            }
            return "Go back to include archived notes or notes in the Trash, or choose a different export."
        }
    }

    private static func formatWarning(_ warning: BearImport.DetailedWarning) -> (message: String, details: [String])? {
        switch warning {
        case .missingLink(let info):
            let effectiveLinkText = (info.isBearID && info.linkText == info.target) ? nil : info.linkText
            let message: String
            if let linkText = effectiveLinkText {
                switch info.kind {
                case .note:
                    message = "“\(info.output)” links to “\(linkText)”, a note we couldn’t find. We’ll leave the link as it is."
                case .file:
                    message = "“\(info.output)” links to “\(linkText)”, a file we couldn’t find. We’ll leave the link as it is."
                case .unknown:
                    message = "“\(info.output)” links to “\(linkText)”, which we couldn’t find. We’ll leave the link as it is."
                }
            } else {
                switch info.kind {
                case .note:
                    message = "“\(info.output)” links to a note we couldn’t find. We’ll leave the link as it is."
                case .file:
                    message = "“\(info.output)” links to a file we couldn’t find. We’ll leave the link as it is."
                case .unknown:
                    message = "“\(info.output)” links to an item we couldn’t find. We’ll leave the link as it is."
                }
            }
            var details = [String]()
            if info.isBearID {
                details.append("Bear ID: \(info.target)")
            } else if !info.target.isEmpty, info.target != effectiveLinkText {
                details.append("Target: \(info.target)")
            }
            if info.source != info.output {
                details.append("Source: \(info.source)")
            }
            return (message, details)
        case .ambiguousLink(let info):
            let effectiveLinkText = (info.isBearID && info.linkText == info.target) ? nil : info.linkText
            let message: String
            if let linkText = effectiveLinkText {
                message = "The link “\(linkText)” in “\(info.output)” could open more than one note. We’ll leave it unchanged."
            } else {
                message = "This link in “\(info.output)” could open more than one note. We’ll leave it unchanged."
            }
            var details = [String]()
            if info.isBearID {
                details.append("Bear ID: \(info.target)")
            } else if !info.target.isEmpty, info.target != effectiveLinkText {
                details.append("Target: \(info.target)")
            }
            if !info.matches.isEmpty {
                details.append("Possible notes: \(info.matches.joined(separator: ", "))")
            }
            if info.source != info.output {
                details.append("Source: \(info.source)")
            }
            return (message, details)
        case .duplicateBearID(let info):
            let count = max(info.outputs.count, info.sources.count)
            let message = count == 2 ? "Two notes share the same Bear ID." : "\(count) notes share the same Bear ID."
            var details = ["Bear ID: \(info.id)"]
            if info.sources == info.outputs {
                details.append("Source notes: \(info.sources.joined(separator: ", "))")
            } else {
                if !info.outputs.isEmpty {
                    details.append("Notes: \(info.outputs.joined(separator: ", "))")
                }
                if !info.sources.isEmpty {
                    details.append("Sources: \(info.sources.joined(separator: ", "))")
                }
            }
            return (message, details)
        case .checkAttachments(let path):
            return ("Check attachments in \(path)", [])
        case .omitted(let path):
            if LibraryFileSystem.pathComponents(path).contains(where: { $0 == ".DS_Store" || $0.hasPrefix("._") || $0 == "__MACOSX" }) {
                return nil
            }
            return ("Skipped \(path)", [])
        case .renamed(let old, let new):
            return ("Renamed \(old) → \(new)", [])
        case .normalized(let old, let new):
            return ("Changed tag \(old) → \(new)", [])
        case .collision(let first, let second):
            return ("Tags will merge · \(first) and \(second)", [])
        }
    }

    @concurrent private func publish(libraries: [LibraryRecord]) async throws -> FilesystemIdentity {
        try Self.validate(snapshot.destination, libraries: libraries)
        try Task.checkCancellation()
        do {
            return try snapshot.publishWithStageTracking {
                try Self.validate(snapshot.destination, libraries: libraries)
            }
        } catch let failure as BearImport.CleanupFailure {
            throw Problem.cleanup(failure.stage)
        }
    }

    @MainActor func open(in store: AppStore) async throws -> LibraryRecord {
        let identity = try await publish(libraries: store.libraries)
        // Publication is final. Even a late cancellation must finish registration.
        return try register(in: store, identity: identity)
    }

    @MainActor func register(in store: AppStore, identity: FilesystemIdentity) throws -> LibraryRecord {
        guard LibraryFileSystem.filesystemIdentity(of: snapshot.destination) == identity,
              let library = store.addLibrary(url: snapshot.destination) else {
            throw Problem.registration(snapshot.destination, identity)
        }
        return library
    }

    static func message(_ error: Error, destination: URL? = nil) -> String {
        notice(for: error, destination: destination).message
    }

    static func notice(for error: Error, destination: URL? = nil) -> BearProblemNotice {
        if let problem = error as? Problem {
            switch problem {
            case .overlap:
                return BearProblemNotice(
                    message: "Choose a separate folder for your Bear notes. It can’t contain another library or sit inside one.",
                    highlightSaveIn: true
                )
            case .invalidName(let reason):
                return folderNameNotice(for: reason)
            case .registration(let url, _):
                return BearProblemNotice(
                    message: "Your notes are in “\(url.lastPathComponent)”, but we couldn’t add it to Neon Ink. Check the folder in Finder, then try again.",
                    details: ["Folder: \(url.path)"]
                )
            case .cleanup(let stage):
                return BearProblemNotice(
                    message: "The import stopped. A hidden folder may still be in “\(stage.parent.lastPathComponent)”. Check it in Finder before trying again.",
                    details: ["Save location: \(stage.parent.path)", "Hidden folder: \(stage.name)"],
                    stageLocation: stage
                )
            }
        }
        if let issue = error as? BearImport.SourceIssue {
            switch issue {
            case .emptyExport:
                return BearProblemNotice(
                    message: "We didn’t find any Bear notes in this export. Check that it contains Bear notes, or choose a different export.",
                    details: [exportLimitsDetail]
                )
            case .fileTooLarge(let path):
                let name = (path as NSString).lastPathComponent
                return BearProblemNotice(
                    message: "“\(name)” is larger than the 64 MiB per-file limit. Try a smaller export.",
                    details: ["File: \(path)", exportLimitsDetail]
                )
            case .exportTooLarge:
                return BearProblemNotice(
                    message: "This export is larger than the 256 MiB total limit. Try exporting in smaller batches.",
                    details: [exportLimitsDetail]
                )
            case .tooManyEntries:
                return BearProblemNotice(
                    message: "This export has more than 20,000 entries. Try exporting in smaller batches.",
                    details: [exportLimitsDetail]
                )
            case .unreadable:
                return BearProblemNotice(
                    message: "We couldn’t read this export. Check that it contains Bear notes, or try a smaller export.",
                    details: [exportLimitsDetail]
                )
            }
        }
        if let cleanupFailure = error as? BearImport.CleanupFailure {
            return notice(for: Problem.cleanup(cleanupFailure.stage), destination: destination)
        }
        guard let failure = error as? BearImport.Failure else {
            return BearProblemNotice(message: error.localizedDescription)
        }
        switch failure {
        case .invalidEntry(let path):
            return BearProblemNotice(message: "Couldn’t read \(path). Check the export and keep each Markdown note under 4 MiB.")
        case .invalidSource:
            return BearProblemNotice(
                message: "We couldn’t read this export. Check that it contains Bear notes, or try a smaller export.",
                details: [exportLimitsDetail]
            )
        case .unsafePath:
            return BearProblemNotice(message: "Check permissions and avoid linked files. Choose a location outside the export.")
        case .write:
            return BearProblemNotice(message: "Couldn’t save the notes. Check free space and folder permissions.")
        case .conflict(let path):
            return BearProblemNotice(message: "“\(path)” already exists. Choose another name or check for conflicting files in the export.")
        case .cleanup(let stage):
            if let parent = destination?.deletingLastPathComponent() {
                return BearProblemNotice(
                    message: "The import stopped. A hidden folder may still be in “\(parent.lastPathComponent)”. Check it in Finder before trying again.",
                    details: ["Save location: \(parent.path)", "Hidden folder: \(stage)"]
                )
            }
            return BearProblemNotice(
                message: "The import stopped. A hidden folder may still be in the chosen save folder. Check it in Finder before trying again.",
                details: ["Hidden folder: \(stage)"]
            )
        case .emptySelection:
            return BearProblemNotice(message: "No notes to import. Go back to include archived notes or notes in the Trash, or choose a different export.")
        }
    }

    private static func folderNameNotice(for reason: BearImport.FolderNameIssue) -> BearProblemNotice {
        switch reason {
        case .empty:
            return BearProblemNotice(
                message: "Enter a folder name like “Bear Notes”.",
                details: [folderNameRulesDetail]
            )
        case .leadingPeriod:
            return BearProblemNotice(
                message: "Choose a folder name that doesn’t start with a period, like “Bear Notes”.",
                details: [folderNameRulesDetail]
            )
        case .slash:
            return BearProblemNotice(
                message: "Choose a folder name without slashes, like “Bear Notes”.",
                details: [folderNameRulesDetail]
            )
        case .colon:
            return BearProblemNotice(
                message: "Choose a folder name without colons, like “Bear Notes”.",
                details: [folderNameRulesDetail]
            )
        case .controlCharacters:
            return BearProblemNotice(
                message: "Remove hidden control characters from the folder name, or try “Bear Notes”.",
                details: [folderNameRulesDetail]
            )
        case .tooLong(let byteCount):
            return BearProblemNotice(
                message: "Choose a shorter folder name like “Bear Notes”.",
                details: ["Folder names can be up to 255 UTF-8 bytes (this name is \(byteCount) bytes)."]
            )
        case .multiple:
            return BearProblemNotice(
                message: "Try a short folder name like “Bear Notes”. Leave out slashes and colons, and don’t start with a period.",
                details: [folderNameRulesDetail]
            )
        }
    }
}
