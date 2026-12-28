import AppKit
import Darwin
import NeonInkCore
import os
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

struct NoteBuffer: Codable, Identifiable, Sendable, Equatable {
    var id: UUID
    var location: NoteLocation?
    var parent: LibraryRootIdentity?
    var requiresChoice = false
    var text = ""
    var name = ""
    var selection = EditorSelection()

    func matchesRecovery(_ other: Self) -> Bool {
        // Swift String equality normalizes Unicode. Keep distinct source bytes.
        self == other && text.utf8.elementsEqual(other.text.utf8) && name.utf8.elementsEqual(other.name.utf8)
    }

    var untouched: Bool { text.isEmpty && name.isEmpty }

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
            if oldValue.name != buffer.name || oldValue.text != buffer.text {
                nameError = nil
                nameErrorBlocksFilename = false
                proposed = NoteBuffer.filename(buffer.name.isEmpty ? NoteBuffer.suggestion(buffer.text) : buffer.name)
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
    var editingPath = false
    var probe: Task<Void, Never>?
    var probeID = UUID()
    weak var editor: MarkdownSourceTextView?
    var authorization: LibraryCreationPermit?
    var scrollOrigin: NSPoint?
    let attachmentReceipts = AttachmentReceipts()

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
        if buffer.requiresChoice { return "Choose where to save this note." }
        return nil
    }

    func warningMessage(folderName: String? = nil) -> String? {
        if let warning = nameWarning(folderName: folderName) { return warning }
        if buffer.requiresChoice { return "Choose where to save this note." }
        return nil
    }

    func focus() {
        guard let editor, let window = editor.window else { return }
        window.makeFirstResponder(editor)
    }
}

/// The profile owns provisional notes. No DocumentID enters the catalog until publication.
@MainActor @Observable
final class NoteDrafts {
    private let file: URL
    private let queue = DispatchQueue(label: "NeonInk.NoteRecovery", qos: .utility)
    private var pending: Task<Void, Never>?
    var items: [NoteDraft] = [] {
        didSet { if !restoring { schedule() } }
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

    var active: NoteDraft?
    var history: [UUID] = []
    var savedSelection: (DocumentID, EditorSelection)?
    var previousPane: WorkspaceMiddlePane = .documents
    var previousSidebar: SidebarSelection = .allLibraries
    weak var previousResponder: NSResponder?
    var recoveryError: String?
    var recoveryDetailPath: String? { protectedFile ? file.path : nil }
    var recent: [NoteLocation] = []

    private var restoring = false
    private static let copyUnavailable = "We can’t keep a copy of your unsaved notes. Save each note or copy its text before quitting."
    private var protectedFile = false
    private var recoveryRead: Task<Recovery, Never>?
    private var cleanupWarningShown = false

    /// A queued write must compare with the last successful write, even if its
    /// main-actor completion was superseded. Each reopen starts a new baseline.
    private struct FileVersion: Equatable, Sendable {
        let inode: ino_t
        let bytes: Data

        static func read(_ url: URL) throws -> Self? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw CocoaError(.fileReadUnknown)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
            return try Self(inode: info.st_ino, bytes: handle.readToEnd() ?? Data())
        }
    }

    private struct Baseline: Sendable {
        var version: FileVersion?
        var preserveOriginal = false
    }

    /// A queued write must compare with the last successful write, even if its
    /// main-actor completion was superseded. Each reopen starts a new baseline.
    private var baseline = OSAllocatedUnfairLock(initialState: Baseline())

    init(state: URL, preserveOriginal: Bool = false) {
        file = state.appendingPathExtension("notes")
        restore(Self.readRecovery(file), preserveOriginal: preserveOriginal)
    }

    private enum Recovery: Sendable {
        case records([NoteBuffer], FileVersion?)
        case preserved(URL)
        case unavailable
    }

    nonisolated static func isVerifiedRegularFile(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private nonisolated static func readRecovery(_ file: URL) -> Recovery {
        do {
            guard let version = try FileVersion.read(file) else { return .records([], nil) }
            if let records = try? JSONDecoder().decode([NoteBuffer].self, from: version.bytes) {
                return .records(records, version)
            }
            let backup = file.appendingPathExtension(UUID().uuidString)
            var error: NSError?
            var recovery = Recovery.unavailable
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: .forMoving, error: &error) { url in
                guard (try? FileVersion.read(url)) == version else { return }
                do {
                    try FileManager.default.moveItem(at: url, to: backup)
                    recovery = .preserved(backup)
                } catch { return }
            }
            return recovery
        } catch { return .unavailable }
    }

    private nonisolated static func preserve(_ data: Data, at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
    }

    private func restore(_ recovery: Recovery, preserveOriginal: Bool) {
        restoring = true
        defer { restoring = false }
        switch recovery {
        case .records(let records, let version):
            protectedFile = false
            var seen = Dictionary(grouping: items.map(\.buffer), by: \.id)
            var conflict = false
            for var record in records {
                if record.parent == nil { record.requiresChoice = true }
                if let prior = seen[record.id] {
                    if prior.contains(where: record.matchesRecovery) { continue }
                    conflict = true
                    seen[record.id, default: []].append(record)
                    record.id = UUID()
                    record.requiresChoice = true
                } else {
                    seen[record.id] = [record]
                }
                let item = NoteDraft(record)
                item.owner = self
                items.append(item)
            }
            baseline = OSAllocatedUnfairLock(initialState: Baseline(version: version, preserveOriginal: preserveOriginal || conflict))
            if conflict {
                launchNotice = RecoveryNotice(
                    title: "Note recovery",
                    message: "We found different versions of an unsaved note. Choose Resume Note to review each version and save the ones you want."
                )
            }
        case .preserved(let backup):
            protectedFile = false
            baseline = OSAllocatedUnfairLock(initialState: Baseline())
            let verifiedURL = Self.isVerifiedRegularFile(backup) ? backup : nil
            launchNotice = RecoveryNotice(
                title: "Note recovery",
                message: "We couldn’t reopen your unsaved notes. We kept the original file.",
                detailPath: backup.path,
                revealURL: verifiedURL
            )
        case .unavailable:
            if !protectedFile {
                launchNotice = RecoveryNotice(
                    title: "Note recovery",
                    message: "We can’t open your unsaved notes right now. Before you quit, save each note to a folder or copy its text somewhere safe.",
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

    func park() {
        guard let current = active else { return }
        current.scrollOrigin = current.editor?.enclosingScrollView?.contentView.bounds.origin
        current.editingPath = false
        if current.buffer.untouched && !current.saving { items.removeAll { $0 === current } }
        active = nil
        history.removeAll()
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

    private enum WriteResult: Sendable {
        case saved, changed, failed
    }

    /// Invalidate completions from both earlier edits and earlier attempts at the same edit.
    private func snapshot() -> (UUID, @Sendable () -> WriteResult) {
        pending?.cancel()
        pending = nil
        generation = UUID()
        let records = items.map(\.buffer).filter { !$0.untouched }
        return (generation, { [file, protectedFile, baseline] in
            guard !protectedFile else { return .failed }
            do {
                let data: Data? = if records.isEmpty { nil } else { try JSONEncoder().encode(records) }
                if data != nil {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
                var error: NSError?
                var result = WriteResult.failed
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: data == nil ? .forDeleting : .forReplacing, error: &error) { url in
                    result = baseline.withLock { expected in
                        do { return try Self.write(data, to: url, expected: &expected) }
                        catch { return .failed }
                    }
                }
                return result
            } catch { return .failed }
        })
    }

    private nonisolated static func write(_ data: Data?, to url: URL, expected: inout Baseline) throws -> WriteResult {
        let current = try FileVersion.read(url)
        guard current == expected.version else { return .changed }
        if let current, expected.preserveOriginal {
            try preserve(current.bytes, at: url.appendingPathExtension(UUID().uuidString))
            expected.preserveOriginal = false
            guard try FileVersion.read(url) == current else { return .changed }
        }
        if let data {
            try data.write(to: url, options: .atomic)
            guard let written = try FileVersion.read(url), written.bytes == data else { return .changed }
            expected = Baseline(version: written)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } else if current != nil {
            try FileManager.default.removeItem(at: url)
            expected = Baseline()
        }
        return .saved
    }

    private func finish(_ token: UUID, result: WriteResult) {
        guard token == generation else { return }
        let success = result == .saved
        dirty = !success
        if result == .changed {
            protectedFile = true
            launchNotice = RecoveryNotice(
                title: "Note recovery",
                message: needsFlush
                    ? "Your recovery file changed elsewhere. Choose Retry in an unsaved note to reopen the file alongside your edits."
                    : "Your recovery file changed elsewhere. We left it untouched. You may see those notes the next time you open Neon Ink.",
                detailPath: file.path
            )
        }
        if !success, !needsFlush, !protectedFile, !cleanupWarningShown, launchNotice == nil {
            launchNotice = RecoveryNotice(
                title: "Note cleanup",
                message: "We couldn’t remove an old recovery copy. You might see it again the next time you open Neon Ink, even if you saved or discarded it."
            )
            cleanupWarningShown = true
        }
        if protectedFile {
            recoveryError = Self.copyUnavailable
        } else {
            recoveryError = needsFlush ? "We couldn’t keep a copy of your latest edits. Save your notes or choose Retry before quitting." : nil
        }
    }

    @discardableResult
    func flush() -> Bool {
        guard dirty else { return true }
        let (token, write) = snapshot()
        finish(token, result: queue.sync(execute: write))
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
        restore(recovery, preserveOriginal: true)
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
            let result = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: write()) }
            }
            guard token == generation else { continue }
            finish(token, result: result)
            return !needsFlush
        }
        return true
    }

    func persist() {
        guard dirty else { return }
        let (token, write) = snapshot()
        queue.async { [weak self] in
            let result = write()
            Task { @MainActor in self?.finish(token, result: result) }
        }
    }
}
