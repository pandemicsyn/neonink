import Foundation

public enum MCPAccessLevel: String, Codable, Sendable, CaseIterable, Equatable, Hashable {
    case off
    case readOnly
    case readWrite

    public var allowsRead: Bool {
        self != .off
    }

    public var allowsWrite: Bool {
        self == .readWrite
    }

    /// Canonical snake_case wire representation for MCP tool payloads.
    public var wireValue: String {
        switch self {
        case .off: return "off"
        case .readOnly: return "read_only"
        case .readWrite: return "read_write"
        }
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .readOnly: return "Read Only"
        case .readWrite: return "Read & Write"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .off:
            return "Private to Neon Ink. Agents cannot discover, search, read, or modify this library."
        case .readOnly:
            return "Agents can search, read outlines, read Markdown sections, read HTML reports, and follow backlinks inside non-excluded files."
        case .readWrite:
            return "Agents can also create files, update Markdown sections, replace HTML reports, and request review with revision checks."
        }
    }
}

/// Fail-closed errors returned by `MCPAccessStore`.
///
/// Error descriptions intentionally omit filesystem paths, library names, and any other metadata
/// so private roots can never be discovered through error messages.
public enum MCPAccessError: Error, LocalizedError, Equatable, Sendable {
    case accessDenied
    case writeAccessRequired
    case invalidState
    case invalidGrantState
    case persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Access to the requested library is not allowed."
        case .writeAccessRequired:
            return "Read and write access is required for this operation."
        case .invalidState:
            return "Library state is unavailable or invalid."
        case .invalidGrantState:
            return "Library sharing configuration is invalid."
        case .persistenceFailed:
            return "Could not save library sharing settings."
        }
    }
}

public struct MCPSharedLibrary: Equatable, Hashable, Sendable {
    public let library: LibraryRecord
    public let accessLevel: MCPAccessLevel

    public init(library: LibraryRecord, accessLevel: MCPAccessLevel) {
        self.library = library
        self.accessLevel = accessLevel
    }
}

/// App-facing grant status for a registered library.
///
/// Never expose this diagnostic enum over MCP wire responses; MCP callers must use
/// `MCPAccessStore.sharedLibraries()`, `sharedLibraryGrants()`, or `authorize(libraryID:write:)`.
public enum MCPGrantStatus: Equatable, Hashable, Sendable {
    case off
    case active(MCPAccessLevel)
    case inactiveRootUnavailable(configuredLevel: MCPAccessLevel)
    case invalidatedRootMismatch(configuredLevel: MCPAccessLevel)

    public var effectiveLevel: MCPAccessLevel {
        switch self {
        case .active(let level):
            return level
        case .off, .inactiveRootUnavailable, .invalidatedRootMismatch:
            return .off
        }
    }

    public var configuredLevel: MCPAccessLevel {
        switch self {
        case .off:
            return .off
        case .active(let level),
             .inactiveRootUnavailable(let level),
             .invalidatedRootMismatch(let level):
            return level
        }
    }

    public var isBlocked: Bool {
        switch self {
        case .inactiveRootUnavailable, .invalidatedRootMismatch:
            return true
        case .off, .active:
            return false
        }
    }
}

public struct MCPAccessDiagnostics: Equatable, Sendable {
    public let statusByLibraryID: [UUID: MCPGrantStatus]
    public let error: MCPAccessError?

    public init(statusByLibraryID: [UUID: MCPGrantStatus], error: MCPAccessError?) {
        self.statusByLibraryID = statusByLibraryID
        self.error = error
    }
}
