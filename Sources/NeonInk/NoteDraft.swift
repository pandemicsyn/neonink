import AppKit
import Darwin
import NeonInkCore
import SwiftUI

struct NoteLocation: Codable, Hashable, Sendable {
    let library: LibraryRecord
    let directory: String

    init(_ record: LibraryRecord, _ directory: String = "") {
        library = LibraryRecord(id: record.id, displayName: record.displayName, rootPath: record.rootPath,
                                exclusions: record.exclusions, rootIdentity: record.rootIdentity)
        self.directory = directory
    }

    func matches(_ current: LibraryRecord) -> Bool {
        library.id == current.id && library.rootPath == current.rootPath &&
            library.exclusions == current.exclusions && current.rootIdentity.map { library.rootIdentity?.matches($0) == true } == true
    }
}

struct NoteBuffer: Codable, Identifiable, Sendable {
    let id: UUID
    var location: NoteLocation?
    var parent: LibraryRootIdentity?
    var requiresChoice = false
    var text = ""
    var name = ""
    var selection = EditorSelection()
    /// Only present in recovery records containing edits made after creation
    /// but before the file editor took ownership of the draft.
    var createdFile: DocumentID?
    var createdRevision: String?

    var untouched: Bool { text.isEmpty && name.isEmpty }

    /// Compare against the bytes we wrote, even after a restart. Never open
    /// a library file just to restore a draft, or drop edits from an older
    /// record that didn't include the original revision.
    var recoveryRecord: NoteBuffer? {
        guard !untouched else { return nil }
        guard createdFile != nil else { return self }
        if let createdRevision, DocumentRevisionHasher.sha256Hex(data: Data(text.utf8)) == createdRevision { return nil }
        var recovery = self
        recovery.requiresChoice = true
        return recovery
    }

    static func suggestion(_ text: String) -> String {
        var lines = text.prefix(16384).split(whereSeparator: \.isNewline)[...]
        if lines.first == "---" {
            lines = lines.dropFirst().drop(while: { $0 != "---" && $0 != "..." }).dropFirst()
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { break }
            let title = trimmed.replacingOccurrences(of: #"^(?:#{1,6}|[-+*>]|\d+[.)])(?:\s+|$)"#, with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.whitespaces))
                .filter { !$0.isEmpty }.joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            var short = String(title.prefix(52))
            while short.utf8.count > 220 { short.removeLast() }
            if !short.isEmpty { return short }
        }
        return "Untitled"
    }

    static func filename(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return DocumentFormat.from(fileExtension: (trimmed as NSString).pathExtension) == .markdown ? trimmed : trimmed + ".md"
    }
}

@MainActor @Observable
final class NoteDraft: Identifiable {
    let id: UUID
    var buffer: NoteBuffer {
        didSet {
            if oldValue.name != buffer.name || !SourceTextCodec.utf8BytesEqual(oldValue.text, buffer.text) {
                nameError = nil
                nameErrorBlocksFilename = false
                proposed = NoteBuffer.filename(buffer.name.isEmpty ? NoteBuffer.suggestion(buffer.text) : buffer.name)
                requestAutosave()
            }
            owner?.schedule()
        }
    }

    weak var owner: NoteDrafts?
    var proposed: String
    var taken = Set<String>()
    var nameError: String?
    var nameErrorBlocksFilename = false
    var focusNameRequest = 0
    var accessError: String?
    var disconnected = false
    var saving = false
    private(set) var wantsAutosave = false

    func requestAutosave() {
        wantsAutosave = true
        owner?.autosave?.edited(self)
    }

    var hasContent: Bool {
        buffer.text.contains { !$0.isWhitespace } || buffer.name.contains { !$0.isWhitespace }
    }

    var canSaveToCurrentFolder: Bool {
        !confirmingDiscard && !disconnected
            && buffer.location != nil && !buffer.requiresChoice && !isNameBlocked && hasContent
    }

    var canAutosave: Bool { wantsAutosave && !editingPath && canSaveToCurrentFolder }

    var saveStatus: String {
        if saving || owner?.autosave?.hasWork(for: self) == true { return "Saving…" }
        if hasContent { return "Private draft" }
        return "Saves automatically"
    }

    var showsSource = false
    var confirmingDiscard = false {
        didSet { if oldValue != confirmingDiscard { owner?.autosave?.edited(self) } }
    }

    var editingPath = false {
        didSet { if oldValue != editingPath { owner?.autosave?.edited(self) } }
    }

    var probe: Task<Void, Never>?
    var probeID = UUID()
    weak var editor: MarkdownSourceTextView?
    var authorization: LibraryCreationPermit?
    var scrollOrigin: NSPoint?

    func didCreateFile(_ id: DocumentID, revision: String) {
        buffer.createdFile = id
        buffer.createdRevision = revision
        owner?.persist()
    }

    func chooseNewDestination() {
        buffer.createdFile = nil
        buffer.createdRevision = nil
        buffer.parent = nil
        buffer.requiresChoice = false
    }

    init(_ buffer: NoteBuffer) {
        id = buffer.id
        self.buffer = buffer
        proposed = NoteBuffer.filename(buffer.name.isEmpty ? NoteBuffer.suggestion(buffer.text) : buffer.name)
    }

    func nextAvailable(from candidate: String) -> String {
        let path = candidate as NSString
        var number = 2
        var result = candidate
        while taken.contains(result.lowercased()) {
            result = "\(path.deletingPathExtension) \(number).\(path.pathExtension)"
            number += 1
        }
        return result
    }

    var available: String { nextAvailable(from: proposed) }

    var hasBlankManualName: Bool {
        !buffer.name.isEmpty && buffer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var manualNameError: String? {
        buffer.name.isEmpty ? nil : LibraryCreationMessage.nameError(buffer.name, kind: .note)
    }

    var hasManualConflict: Bool {
        !buffer.name.isEmpty && manualNameError == nil && available != proposed
    }

    var isNameBlocked: Bool {
        manualNameError != nil || hasManualConflict || nameErrorBlocksFilename
    }

    var filename: String { buffer.name.isEmpty ? available : proposed }

    var displayTitle: String { hasBlankManualName ? "Choose a file name" : filename }

    var destinationFolderName: String? {
        guard let location = buffer.location else { return nil }
        if let folder = location.directory.unicodeScalars.split(separator: "/").last.map(String.init), !folder.isEmpty {
            return folder
        }
        return location.library.displayName
    }

    func manualConflictMessage(folderName: String? = nil) -> String {
        let folder = folderName ?? destinationFolderName
        if let folder, !folder.isEmpty {
            return "“\(proposed)” is taken in \(folder)."
        }
        return "“\(proposed)” is taken."
    }

    var suggestionNotice: String? {
        guard nameError == nil, buffer.name.isEmpty, available != proposed else { return nil }
        return "“\(proposed)” is taken. We’ll use “\(available)”."
    }

    var markdownExtensionSuggestion: String? {
        guard manualNameError == nil else { return nil }
        let base = (filename as NSString).deletingPathExtension as NSString
        guard DocumentFormat.from(fileExtension: base.pathExtension) == .html else { return nil }
        let stem = base.deletingPathExtension
        guard !stem.isEmpty else { return nil }
        let ext = (filename as NSString).pathExtension
        return nextAvailable(from: "\(stem).\(ext)")
    }

    func nameWarning(folderName: String? = nil) -> String? {
        if let nameError { return nameError }
        if let manualNameError { return manualNameError }
        if hasManualConflict { return manualConflictMessage(folderName: folderName) }
        return nil
    }

    var folderWarning: String? {
        if let accessError { return accessError }
        if buffer.requiresChoice { return destinationWarning }
        return nil
    }

    private var destinationWarning: String {
        if let created = buffer.createdFile {
            return "Saved \(created.fileName). Choose where to keep a copy with your later edits."
        }
        return "Choose where to save this note."
    }

    func warningMessage(folderName: String? = nil) -> String? {
        if let warning = nameWarning(folderName: folderName) { return warning }
        if buffer.requiresChoice { return destinationWarning }
        return nil
    }

    var warning: String? { warningMessage() }

    func focus() {
        guard let editor, let window = editor.window else { return }
        window.makeFirstResponder(editor)
    }
}

/// The profile owns provisional notes. No DocumentID enters the catalog until publication.
@MainActor @Observable
final class NoteDrafts {
    var autosave: NewNoteAutosave?
    private let file: URL
    private let queue = DispatchQueue(label: "NeonInk.NoteRecovery", qos: .utility)
    private var pending: Task<Void, Never>?
    var items: [NoteDraft] = [] {
        didSet {
            if let autosave {
                let retained = Set(items.map(\.id))
                for draft in oldValue where !retained.contains(draft.id) { autosave.cancel(draft) }
            }
            if !restoring { schedule() }
        }
    }

    struct RecoveryNotice: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let message: String
        let detailPath: String?
        let revealURL: URL?

        init(id: UUID = UUID(), title: String, message: String, detailPath: String? = nil, revealURL: URL? = nil) {
            self.id = id
            self.title = title
            self.message = message
            self.detailPath = detailPath
            self.revealURL = revealURL
        }
    }

    private var generation = UUID()
    private var dirty = false
    var needsFlush: Bool { dirty && items.contains { !$0.buffer.untouched } }
    var launchNotice: RecoveryNotice?

    /// A previous note can finish saving while the writer is already in
    /// another draft. Keep its place until navigation actually commits.
    enum Visit: Equatable {
        case draft(UUID)
        indirect case file(NavigationEntry)
    }

    var active: NoteDraft?
    var history: [Visit] = []
    var savedHistory: [NavigationEntry] {
        history.compactMap {
            guard case .file(let entry) = $0 else { return nil }
            return entry
        }
    }

    func updateSavedHistory(_ transform: (NavigationEntry) -> NavigationEntry?) {
        history = history.compactMap { visit in
            guard case .file(let entry) = visit else { return visit }
            return transform(entry).map(Visit.file)
        }
    }

    /// Keep the editor on screen and accepting input until the file opens.
    /// During that handoff, navigation targets the saved file.
    var opening: NoteDraft?
    var presented: NoteDraft? { active ?? opening }
    var previousPane: WorkspaceMiddlePane = .documents
    var previousSidebar: SidebarSelection = .allLibraries
    weak var previousResponder: NSResponder?
    var recoveryError: String?
    var recoveryDetailPath: String? { protectedFile ? file.path : nil }
    var recent: [NoteLocation] = []

    private var restoring = false
    private static let copyUnavailable = "We can’t keep a copy of your drafts. Save each note or copy its text before quitting."
    private var protectedFile = false
    private var recoveryRead: Task<Recovery, Never>?
    private var cleanupWarningShown = false

    init(state: URL) {
        file = state.appendingPathExtension("notes")
        restore(Self.readRecovery(file))
    }

    private enum Recovery: Sendable {
        case records([NoteBuffer])
        case preserved(URL)
        case unavailable
    }

    nonisolated static func isVerifiedRegularFile(_ file: URL) -> Bool {
        (try? hasRegularFile(file)) == true
    }

    /// fileExists also returns false when a parent is inaccessible. Only ENOENT means
    /// there's no prior writing to protect. Never move or remove a directory or symlink.
    private nonisolated static func hasRegularFile(_ file: URL) throws -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        return true
    }

    private nonisolated static func readRecovery(_ file: URL) -> Recovery {
        do {
            guard try hasRegularFile(file) else { return .records([]) }
            let data = try Data(contentsOf: file)
            do {
                return try .records(JSONDecoder().decode([NoteBuffer].self, from: data).compactMap(\.recoveryRecord))
            } catch {
                let backup = file.appendingPathExtension(UUID().uuidString)
                try FileManager.default.moveItem(at: file, to: backup)
                return .preserved(backup)
            }
        } catch { return .unavailable }
    }

    private func restore(_ recovery: Recovery) {
        restoring = true
        defer { restoring = false }
        switch recovery {
        case .records(let records):
            protectedFile = false
            var ids = Set(items.map(\.id))
            for record in records where ids.insert(record.id).inserted {
                let item = NoteDraft(record)
                if item.buffer.parent == nil { item.buffer.requiresChoice = true }
                item.owner = self
                items.append(item)
            }
        case .preserved(let backup):
            protectedFile = false
            let verifiedURL = Self.isVerifiedRegularFile(backup) ? backup : nil
            launchNotice = RecoveryNotice(
                title: "Draft recovery",
                message: "We couldn’t reopen your drafts. We kept the original file.",
                detailPath: backup.path,
                revealURL: verifiedURL
            )
        case .unavailable:
            if !protectedFile {
                launchNotice = RecoveryNotice(
                    title: "Draft recovery",
                    message: "We can’t open your saved drafts right now. Before you quit, save each note to a folder or copy its text somewhere safe.",
                    detailPath: file.path,
                    revealURL: nil
                )
            }
            protectedFile = true
            recoveryError = Self.copyUnavailable
        }
    }

    static func canReconnect(_ location: NoteLocation, libraries: [LibraryRecord], offline: Set<UUID>) -> Bool {
        guard let current = libraries.first(where: { $0.id == location.library.id }) else { return false }
        return offline.contains(current.id) || current.rootIdentity == nil
    }

    static func unavailableFolderMessage(for location: NoteLocation, libraries: [LibraryRecord], offline: Set<UUID>) -> String {
        if canReconnect(location, libraries: libraries, offline: offline) {
            return "We can’t reach this folder. Choose another folder or reconnect the library."
        }
        if libraries.contains(where: { $0.id == location.library.id }) {
            return "This folder changed. Check where to save your note and choose the folder again."
        }
        return "Choose a folder for this note."
    }

    static func probeFailureMessage(error: Error, location: NoteLocation, libraries: [LibraryRecord], offline: Set<UUID>) -> String {
        switch error {
        case DocumentWriteError.rootIdentityChanged:
            return "This folder changed. Check where to save your note and choose the folder again."
        case DocumentWriteError.libraryUnavailable:
            return unavailableFolderMessage(for: location, libraries: libraries, offline: offline)
        case DocumentWriteError.ioFailure(_, let code) where code == EACCES || code == EPERM:
            return "We can’t reach this folder. Check that you can add files to it in Finder, or choose another folder."
        case DocumentWriteError.fileNotFound:
            return "We can’t reach this folder. Choose another folder."
        default:
            return "Choose a folder for this note."
        }
    }

    func validate(_ libraries: [LibraryRecord], offline: Set<UUID>) {
        for item in items {
            guard let location = item.buffer.location else { continue }
            if !libraries.contains(where: location.matches) || offline.contains(location.library.id) {
                item.disconnected = true
                item.authorization?.revoke()
                item.accessError = Self.unavailableFolderMessage(for: location, libraries: libraries, offline: offline)
            }
        }
    }

    func park(keepingHistory: Bool = false) {
        defer { if !keepingHistory { history.removeAll() } }
        guard let current = active else { return }
        current.scrollOrigin = current.editor?.enclosingScrollView?.contentView.bounds.origin
        current.editingPath = false
        autosave?.finishEditing(current)
        if current.buffer.untouched && !current.saving { items.removeAll { $0 === current } }
        active = nil
        persist()
    }

    func schedule() {
        dirty = true
        generation = UUID()
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { self?.persist() }
        }
    }

    /// Invalidate completions from both earlier edits and earlier attempts at the same edit.
    private func snapshot() -> (UUID, @Sendable () -> Bool) {
        pending?.cancel()
        pending = nil
        generation = UUID()
        let buffers = items.map(\.buffer)
        return (generation, { [file, protectedFile] in
            let fm = FileManager.default
            do {
                guard !protectedFile else { return false }
                let records = buffers.compactMap(\.recoveryRecord)
                let exists = try Self.hasRegularFile(file)
                if records.isEmpty {
                    if exists { try fm.removeItem(at: file) }
                } else {
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(records).write(to: file, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
                return true
            } catch { return false }
        })
    }

    private func finish(_ token: UUID, success: Bool) {
        guard token == generation else { return }
        dirty = !success
        if !success, !needsFlush, !protectedFile, !cleanupWarningShown, launchNotice == nil {
            launchNotice = RecoveryNotice(
                title: "Draft cleanup",
                message: "We couldn’t remove an old draft. You might see it again the next time you open Neon Ink, even if you saved or discarded it."
            )
            cleanupWarningShown = true
        }
        if protectedFile {
            recoveryError = Self.copyUnavailable
        } else {
            recoveryError = needsFlush ? "We couldn’t keep a copy of your latest edits. Save your drafts or choose Retry before quitting." : nil
        }
    }

    @discardableResult
    func flush() -> Bool {
        guard dirty else { return true }
        let (token, write) = snapshot()
        finish(token, success: queue.sync(execute: write))
        return !needsFlush
    }

    /// A foreground retry and a simultaneous Quit must read the old file only
    /// once, merging recovered notes before allowing any new snapshot to write.
    private func reopenRecoveryIfNeeded() async {
        guard protectedFile else { return }
        let read = recoveryRead ?? Task.detached { [file] in Self.readRecovery(file) }
        recoveryRead = read
        let recovery = await read.value
        guard recoveryRead == read else { return }
        recoveryRead = nil
        restore(recovery)
        if !protectedFile { recoveryError = nil }
    }

    func retryRecovery() async {
        guard protectedFile || recoveryError != nil else { return }
        await reopenRecoveryIfNeeded()
        if !protectedFile { persist() }
    }

    func flushBeforeClosing() async -> Bool {
        if needsFlush { await reopenRecoveryIfNeeded() }
        while needsFlush {
            let (token, write) = snapshot()
            let success = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: write()) }
            }
            guard token == generation else { continue }
            finish(token, success: success)
            return !needsFlush
        }
        return true
    }

    func persist() {
        guard dirty else { return }
        let (token, write) = snapshot()
        queue.async { [weak self] in
            let success = write()
            Task { @MainActor in self?.finish(token, success: success) }
        }
    }
}
