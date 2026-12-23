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
                proposed = NoteBuffer.filename(buffer.name.isEmpty ? NoteBuffer.suggestion(buffer.text) : buffer.name)
            }
            owner?.schedule()
        }
    }

    weak var owner: NoteDrafts?
    var proposed: String
    var taken = Set<String>()
    var nameError: String?
    var accessError: String?
    var disconnected = false
    var saving = false
    var editingPath = false
    var probe: Task<Void, Never>?
    var probeID = UUID()
    weak var editor: MarkdownSourceTextView?
    var authorization: LibraryCreationPermit?
    var scrollOrigin: NSPoint?

    init(_ buffer: NoteBuffer) {
        id = buffer.id
        self.buffer = buffer
        proposed = NoteBuffer.filename(buffer.name.isEmpty ? NoteBuffer.suggestion(buffer.text) : buffer.name)
    }

    var available: String {
        let path = proposed as NSString
        var number = 2
        var candidate = proposed
        while taken.contains(candidate.lowercased()) {
            candidate = "\(path.deletingPathExtension) \(number).\(path.pathExtension)"
            number += 1
        }
        return candidate
    }

    var filename: String { buffer.name.isEmpty ? available : proposed }
    var warning: String? {
        if let nameError { return nameError }
        if buffer.requiresChoice { return "Choose a folder to confirm the destination." }
        if available != proposed {
            return buffer.name.isEmpty ? "Name in use. Save will create \(available)." : "Name in use. Try \(available)."
        }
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

    private var generation = UUID()
    private var dirty = false
    var needsFlush: Bool { dirty && items.contains { !$0.buffer.untouched } }
    var launchWarning: String?
    var active: NoteDraft?
    var history: [UUID] = []
    var savedSelection: (DocumentID, EditorSelection)?
    var previousPane: WorkspaceMiddlePane = .documents
    var previousSidebar: SidebarSelection = .allLibraries
    weak var previousResponder: NSResponder?
    var recoveryError: String?
    var recent: [NoteLocation] = []

    private var restoring = false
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
                return try .records(JSONDecoder().decode([NoteBuffer].self, from: data))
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
            launchWarning = "Neon Ink couldn’t read your previous drafts. The original recovery file is at \(backup.path)."
        case .unavailable:
            if !protectedFile {
                launchWarning = "Neon Ink couldn’t open the private drafts at \(file.path). Check access before quitting."
            }
            protectedFile = true
            recoveryError = "Private recovery unavailable. Restore access or save your drafts before quitting."
        }
    }

    func validate(_ libraries: [LibraryRecord], offline: Set<UUID>) {
        for item in items {
            guard let location = item.buffer.location else { continue }
            if !libraries.contains(where: location.matches) || offline.contains(location.library.id) {
                item.disconnected = true
                item.authorization?.revoke()
                item.accessError = "Folder unavailable. Reconnect or choose a folder."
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

    /// Invalidate completions from both earlier edits and earlier attempts at the same edit.
    private func snapshot() -> (UUID, @Sendable () -> Bool) {
        pending?.cancel()
        pending = nil
        generation = UUID()
        let records = items.map(\.buffer).filter { !$0.untouched }
        return (generation, { [file, protectedFile] in
            let fm = FileManager.default
            do {
                guard !protectedFile else { return false }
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
        if !success, !needsFlush, !protectedFile, !cleanupWarningShown, launchWarning == nil {
            launchWarning = "Neon Ink couldn’t remove an old recovery copy. A saved or discarded draft may reappear at launch."
            cleanupWarningShown = true
        }
        recoveryError = needsFlush ? "Private recovery failed. Save your drafts or retry before quitting." : nil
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
