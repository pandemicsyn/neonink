import AppKit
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
    var authorization: LibraryCreationDraft?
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
    var items: [NoteDraft] = []
    var active: NoteDraft?
    var history: [UUID] = []
    var savedSelection: (DocumentID, EditorSelection)?
    var previousPane: WorkspaceMiddlePane = .documents
    weak var previousResponder: NSResponder?
    var recoveryError: String?
    var recent: [NoteLocation] = []

    init(state: URL) {
        file = state.appendingPathExtension("notes")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            items = try JSONDecoder().decode([NoteBuffer].self, from: Data(contentsOf: file)).map { NoteDraft($0) }
            for item in items {
                item.owner = self
                if item.buffer.parent == nil { item.buffer.requiresChoice = true }
            }
        } catch {
            do {
                try FileManager.default.moveItem(at: file, to: file.appendingPathExtension(UUID().uuidString))
                recoveryError = "Couldn’t read previous drafts. The original recovery file was kept."
            } catch {
                recoveryError = "Private recovery unavailable. Save or copy your writing before quitting."
                unreadable = true
            }
        }
    }

    private var unreadable = false

    func validate(_ libraries: [LibraryRecord], offline: Set<UUID>) {
        for item in items {
            guard let location = item.buffer.location else { continue }
            if !libraries.contains(where: location.matches) || offline.contains(location.library.id) {
                item.disconnected = true
                item.authorization?.revoked.withLock { $0 = true }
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
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { self?.persist() }
        }
    }

    func flush() {
        persist()
        queue.sync {}
    }

    func persist() {
        pending?.cancel()
        pending = nil
        guard !unreadable else { return }
        let records = items.map(\.buffer).filter { !$0.untouched }
        queue.async { [weak self, file] in
            do {
                let fm = FileManager.default
                if records.isEmpty {
                    if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                } else {
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(records).write(to: file, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
                Task { @MainActor in self?.recoveryError = nil }
            } catch {
                Task { @MainActor in self?.recoveryError = "Private recovery failed. Save or copy your writing before quitting." }
            }
        }
    }
}
