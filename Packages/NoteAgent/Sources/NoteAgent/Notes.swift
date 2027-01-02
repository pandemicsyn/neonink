import Foundation

public struct Note: Hashable, Sendable {
    public let library: UUID
    public let path: String

    public init(library: UUID, path: String) throws {
        guard !path.contains("\0"), !path.contains("\\"),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AgentError.invalidCall
        }
        self.library = library
        self.path = path
    }
}

public struct Snapshot: Sendable {
    public let revision: String
    public let markdown: String

    public init(revision: String, markdown: String) {
        self.revision = revision
        self.markdown = markdown
    }
}

public struct Match: Encodable, Sendable {
    public let path: String
    public let snippet: String

    public init(path: String, snippet: String) {
        self.path = path
        self.snippet = snippet
    }
}

/// Bind one host to one conversation. Invalidate it permanently on grant,
/// account or library identity changes, including revoke followed by restore.
/// The host enforces exclusions and safe file access on every operation.
public protocol NoteLibrary: Sendable {
    func checkAccess() async throws
    func search(_ query: String, in library: UUID) async throws -> [Match]
    func backlinks(to note: Note) async throws -> [Match]
    func read(_ note: Note) async throws -> Snapshot
}

/// These are requests for preview. The host must check access and the
/// revision again, preview link changes and obtain approval before applying.
public struct Proposal: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case replace(markdown: String)
        case move(to: Note)
    }

    public let note: Note
    public let revision: String
    public let change: Change
}

public struct Answer: Sendable {
    public let text: String
    public let sources: [Note]
    public let proposals: [Proposal]
}

public enum AgentError: Error, Equatable {
    case unavailable, invalidCall, denied, invalidResponse, budgetExceeded, busy, staleRevision
}

public enum Mode: Sendable {
    case readOnly
    case proposeChanges
}

public enum Operation: String, Sendable {
    case search
    case read = "read_document"
    case backlinks = "get_backlinks"
    case replace = "propose_replacement"
    case move = "propose_move"

    var fields: [String] {
        switch self {
        case .search: ["library_id", "query"]
        case .backlinks, .read: ["library_id", "path"]
        case .replace: ["library_id", "path", "markdown"]
        case .move: ["library_id", "path", "destination_path"]
        }
    }

    var purpose: String {
        switch self {
        case .search: "Search saved notes in one library. Returns relative paths and matching text."
        case .read: "Read a Markdown note by relative path before citing it or proposing changes."
        case .backlinks: "Find notes in this library linking to the specified note."
        case .replace: "Propose the complete revised Markdown for a note read this turn. No changes are saved."
        case .move: "Propose moving or renaming a note read this turn within its library. No changes are saved."
        }
    }
}
