import Foundation
import NeonInkCore

public struct ChangeSession: Hashable, Sendable {
    let agent: String
    let reference: ReviewSessionReference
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

    internal var summary: String {
        guard !files.isEmpty else { return relativePath }
        let count = files.count == 1 ? "1 file" : "\(files.count) files"
        return "\(agentName ?? "Agent") · \(count)"
    }
}

extension RecentlyChangedPresentation {
    /// Match only the final write at a path. An older write can have identical
    /// bytes after a revert, and so can a later save outside Neon Ink. Never use
    /// timestamps to identify an author.
    static func agentRows(
        _ records: [AgentEdit], names: [UUID: String], snapshots: [UUID: LibrarySnapshot]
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
            if let session {
                let key = SessionFile(session: session, document: id)
                if let index = indices[key] {
                    rows[index].editCount += 1
                    continue
                }
                indices[key] = rows.count
            }
            let document = snapshots[id.libraryID]?.documents[id]
            var row = RecentlyChangedRowItem(documentID: id, title: id.fileName, libraryName: name, modifiedAt: edit.timestamp)
            row.editID = edit.id
            row.agentName = edit.metadata?.agent ?? "Agent"
            row.session = session
            row.available = latest && document.map {
                $0.revision == edit.resultingRevision && !edit.wasSavedOver(by: $0)
            } == true
            row.superseded = !row.available && document != nil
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
