import Foundation
import NeonInkCore

public struct ChangeSession: Hashable, Sendable {
    let agent: String
    let reference: ReviewSessionReference
}

/// What Neon Ink knows about the file behind a row.
enum ChangeAvailability: Hashable, Sendable {
    /// The file on disk is this recorded edit, or the row is the file itself.
    case current
    /// The file is still here, but it was saved again after this edit.
    case superseded
    /// The library is connected and has no file at this path. It may have moved.
    case missing
    case offline
    /// The file is known at this path, but the last scan couldn’t read it. It may still be in iCloud.
    case unread
    /// The library hasn’t been scanned yet, so its files may still be there.
    case checking

    var status: String? {
        switch self {
        case .current: nil
        case .superseded: "Open Newer Version"
        case .missing: "Unavailable at this path"
        case .offline: "Library offline"
        case .unread: "Contents not available yet"
        case .checking: "Checking library…"
        }
    }

    var help: String? {
        switch self {
        case .current, .checking: nil
        case .superseded: "This file changed after this edit. Open the version that’s there now."
        case .missing: "The file may have been moved, renamed or deleted. Neon Ink won’t guess where it went."
        case .offline: "Reconnect the library to open this file."
        case .unread: "The file may still be in iCloud, or its folder can’t be read."
        }
    }
}

public extension RecentlyChangedRowItem {
    enum RowKey: Hashable, Sendable {
        case file(DocumentID)
        case edit(UUID)
        case session(ChangeSession)
    }

    var id: RowKey {
        if !files.isEmpty, let session { return .session(session) }
        if let editID { return .edit(editID) }
        return .file(documentID)
    }

    internal func summary(library: (RecentlyChangedRowItem) -> String) -> String {
        files.isEmpty ? relativePath : "\(sessionTitle(library: library)), \(sessionDetail(library: library))"
    }

    /// The newest title supplied for the visible files, otherwise what happened and where.
    internal func sessionTitle(library: (RecentlyChangedRowItem) -> String) -> String {
        if let title = files.lazy.compactMap(\.suppliedTitle).first { return title }
        let operations = Set(files.map(\.operation))
        let verb = switch operations {
        case [.create]: "Created"
        case [.update]: "Updated"
        case [.move]: "Moved"
        default: "Changed"
        }
        guard files.count > 1 else { return "\(verb) \(fileName) in \(Self.folder(files) ?? library(self))" }
        let libraries = Set(files.map(\.documentID.libraryID))
        guard libraries.count == 1 else { return "\(verb) files in \(libraries.count) libraries" }
        return "\(verb) files in \(Self.folder(files) ?? library(self))"
    }

    /// Agent, libraries and count for telling similar sessions apart without expanding them.
    internal func sessionDetail(library: (RecentlyChangedRowItem) -> String) -> String {
        [agentName ?? "Agent", Self.libraryList(sessionLibraries(library: library)), fileCount].joined(separator: " · ")
    }

    internal func sessionLibraries(library: (RecentlyChangedRowItem) -> String) -> [String] {
        var seen: Set<UUID> = []
        return files.filter { seen.insert($0.documentID.libraryID).inserted }.map(library)
    }

    private var fileCount: String { files.count == 1 ? "1\u{a0}file" : "\(files.count)\u{a0}files" }

    private static func libraryList(_ names: [String]) -> String {
        guard names.count > 2, let first = names.first else { return names.joined(separator: " and ") }
        return "\(first) and \(names.count - 1) more libraries"
    }

    /// The deepest folder shared by every file, or nil at the top of a library.
    private static func folder(_ files: [Self]) -> String? {
        var common = files.first?.documentID.directoryPath.split(separator: "/") ?? []
        for file in files.dropFirst() {
            let parts = file.documentID.directoryPath.split(separator: "/")
            common = Array(zip(common, parts).prefix { $0 == $1 }.map(\.0))
        }
        return common.isEmpty ? nil : common.joined(separator: "/")
    }
}

extension RecentlyChangedPresentation {
    /// Match only the final write at a path. An older write can have identical
    /// bytes after a revert, and so can a later save outside Neon Ink. Never use
    /// timestamps to identify an author.
    static func agentRows(
        _ records: [AgentEdit], names: [UUID: String], snapshots: [UUID: LibrarySnapshot], offline: Set<UUID> = []
    ) -> [RecentlyChangedRowItem] {
        struct SessionFile: Hashable {
            let session: ChangeSession
            let document: DocumentID
        }
        var seen = Set<DocumentID>()
        var indices: [SessionFile: Int] = [:]
        var rows: [RecentlyChangedRowItem] = []
        for edit in records.reversed() {
            guard let name = names[edit.libraryID] else { continue }
            let id = DocumentID(libraryID: edit.libraryID, relativePath: edit.path)
            let latest = seen.insert(id).inserted
            let session = edit.metadata?.agent.flatMap { agent in
                edit.metadata?.session.map { ChangeSession(agent: agent, reference: $0) }
            }
            // Keep an offline library’s part of a session. Its other rows return when it reconnects.
            let isOffline = offline.contains(edit.libraryID)
            if isOffline, session == nil { continue }
            if let session {
                let key = SessionFile(session: session, document: id)
                if let index = indices[key] {
                    rows[index].editCount += 1
                    // Edits run newest first. Keep the latest title and how the file first appeared.
                    rows[index].suppliedTitle = rows[index].suppliedTitle ?? edit.metadata?.title
                    rows[index].operation = edit.operation
                    continue
                }
                indices[key] = rows.count
            }
            let document = snapshots[id.libraryID]?.documents[id]
            var row = RecentlyChangedRowItem(documentID: id, title: id.fileName, libraryName: name, modifiedAt: edit.timestamp)
            row.editID = edit.id
            row.agentName = edit.metadata?.agent ?? "Agent"
            row.session = session
            row.suppliedTitle = edit.metadata?.title
            row.operation = edit.operation
            row.revision = edit.resultingRevision
            if isOffline {
                row.availability = .offline
            } else if let document {
                let isCurrent = latest && document.revision == edit.resultingRevision && !edit.wasSavedOver(by: document)
                row.availability = isCurrent ? .current : .superseded
            } else if let snapshot = snapshots[id.libraryID] {
                let mayExist = snapshot.isAwaitingContent(id) || snapshot.isInsideUnlistedFolder(id)
                row.availability = mayExist ? .unread : .missing
            } else {
                row.availability = .checking
            }
            rows.append(row)
        }
        return rows
    }

    /// Group after scoping so the summary and date describe just the visible files.
    static func grouped(_ rows: [RecentlyChangedRowItem]) -> [RecentlyChangedRowItem] {
        var result: [RecentlyChangedRowItem] = []
        var indices: [ChangeSession: Int] = [:]
        for row in rows {
            guard let session = row.session else {
                result.append(row)
                continue
            }
            if let index = indices[session] {
                result[index].files.append(row)
            } else {
                indices[session] = result.count
                var header = row
                header.files = [row]
                result.append(header)
            }
        }
        return result
    }
}
