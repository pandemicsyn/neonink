import Foundation

/// Only the parts of a library registration that affect its scope. A reading position
/// update must not start another directory walk or invalidate a permission choice.
public struct LibraryScopeID: Encodable, Hashable, Sendable {
    public let id: UUID
    public let rootPath: String
    public let rootIdentity: LibraryRootIdentity?
    public let exclusions: [String]

    public init(_ library: LibraryRecord) {
        id = library.id
        rootPath = library.rootPath
        rootIdentity = library.rootIdentity
        exclusions = library.exclusions
    }
}

private func pinnedDirectory(_ library: LibraryRecord) throws -> (PinnedFileAccess.PinnedRoot, LibraryRootIdentity) {
    let root = try PinnedFileAccess.openPinnedRoot(for: library)
    guard let live = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: root.fd),
          PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, liveRootIdentity: live) else {
        root.close()
        throw DocumentReadError.libraryUnavailable(libraryID: library.id)
    }
    return (root, live)
}

/// Computed on this Mac without a grant, starting a server, reading document contents
/// or loading private notes. Excluded directories are reported as paths and never entered.
public struct LibraryAccessPreview: Sendable {
    public let scope: LibraryScopeID
    public let identity: LibraryRootIdentity
    public let documentCount: Int
    public let included: [String]
    public let excluded: [String]
    public let sharedThreadCount: Int
    public let sharedThreadPaths: [String]

    @concurrent
    public static func load(_ library: LibraryRecord, comments: SharedCommentStore) async throws -> Self {
        try Task.checkCancellation()
        guard library.pendingReviewReset == nil else {
            throw DocumentReadError.libraryUnavailable(libraryID: library.id)
        }
        let (root, identity) = try pinnedDirectory(library)
        defer { root.close() }

        var excluded: [String] = []
        let files = try PinnedFileAccess.discoverDocuments(
            under: root, exclusions: library.exclusions,
            localPreview: .agentAccess { path in
                if excluded.count < 5 { excluded.append(path) }
            }
        )
        try Task.checkCancellation()
        let threads = try await comments.allThreads(in: library.id)
        let threadCounts = Dictionary(grouping: threads, by: \.documentID.relativePath).mapValues(\.count)
        var sharedThreadCount = 0
        var sharedThreadPaths: [String] = []
        for file in files where !threadCounts.isEmpty {
            if let count = threadCounts[file.relativePath] {
                sharedThreadCount += count
                if sharedThreadPaths.count < 3 { sharedThreadPaths.append(file.relativePath) }
            }
        }
        try Task.checkCancellation()
        try PinnedFileAccess.verifyPinnedRootUnchanged(root)
        return Self(scope: LibraryScopeID(library), identity: identity,
                    documentCount: files.count, included: files.prefix(5).map(\.relativePath),
                    excluded: excluded.sorted(), sharedThreadCount: sharedThreadCount, sharedThreadPaths: sharedThreadPaths)
    }

    public func matches(_ library: LibraryRecord, liveIdentity: LibraryRootIdentity) -> Bool {
        library.pendingReviewReset == nil && scope == LibraryScopeID(library) && identity.matches(liveIdentity)
    }
}

/// Reuse one metadata scan while typing. A removed rule requires a new scan of what it
/// used to hide. Never descend into folders excluded by both the saved and proposed rules.
public struct ExclusionInventory: Sendable {
    public let scope: LibraryScopeID
    public let identity: LibraryRootIdentity
    private let documents: [String]
    private let caseSensitive: Bool

    public static func scanRules(saved: [String], proposed: [String]) -> [String] {
        let retained = Set(proposed)
        return saved.filter { retained.contains($0) }
    }

    @concurrent
    public static func load(_ library: LibraryRecord) async throws -> Self {
        try load(library, hooks: .init())
    }

    static func load(_ library: LibraryRecord, hooks: PinnedFileAccess.TestHooks) throws -> Self {
        try Task.checkCancellation()
        let (root, identity) = try pinnedDirectory(library)
        defer { root.close() }
        let files = try PinnedFileAccess.discoverDocuments(
            under: root, exclusions: library.exclusions, localPreview: .exclusionInventory, hooks: hooks
        )
        try Task.checkCancellation()
        try PinnedFileAccess.verifyPinnedRootUnchanged(root)
        return Self(scope: LibraryScopeID(library), identity: identity, documents: files.map(\.relativePath),
                    caseSensitive: root.isCaseSensitiveVolume)
    }

    public struct Change: Equatable, Sendable {
        public fileprivate(set) var count = 0
        public fileprivate(set) var sample: [String] = []

        fileprivate mutating func include(_ path: String) {
            count += 1
            if sample.count < 3 { sample.append(path) }
        }
    }

    public struct Impact: Equatable, Sendable {
        public fileprivate(set) var remaining = 0
        public fileprivate(set) var newlyExcluded = Change()
        public fileprivate(set) var newlyIncluded = Change()
        public fileprivate(set) var additionalAgentExclusions = Change()
        public fileprivate(set) var additionalAgentInclusions = Change()
        public fileprivate(set) var removedRules = false

        public var couldBroadenAccess: Bool {
            removedRules || newlyIncluded.count > 0 || additionalAgentInclusions.count > 0
        }
    }

    @concurrent
    public func impact(saved: [String], proposed: [String]) async throws -> Impact {
        guard scope.exclusions == Self.scanRules(saved: saved, proposed: proposed) else {
            throw DocumentReadError.libraryUnavailable(libraryID: scope.id)
        }
        let before = LibraryFileSystem.normalizedExclusions(saved)
        let after = LibraryFileSystem.normalizedExclusions(proposed)
        let lowerBefore = before.map { $0.lowercased() }
        let lowerAfter = after.map { $0.lowercased() }
        var result = Impact()
        result.removedRules = !Set(before).isSubset(of: Set(after))
        for path in documents {
            try Task.checkCancellation()
            let wasHidden = LibraryFileSystem.isPathExcluded(relativePath: path, normalizedExclusions: before)
            let hidden = LibraryFileSystem.isPathExcluded(relativePath: path, normalizedExclusions: after)
            if !hidden { result.remaining += 1 }
            if hidden && !wasHidden { result.newlyExcluded.include(path) }
            if !hidden && wasHidden { result.newlyIncluded.include(path) }
            // MCP also matches case variants on case-insensitive volumes.
            if !caseSensitive {
                let lower = path.lowercased()
                let wasBlocked = wasHidden || LibraryFileSystem.isPathExcluded(relativePath: lower, normalizedExclusions: lowerBefore)
                let blocked = hidden || LibraryFileSystem.isPathExcluded(relativePath: lower, normalizedExclusions: lowerAfter)
                if blocked && !wasBlocked && !hidden { result.additionalAgentExclusions.include(path) }
                if !blocked && wasBlocked && !wasHidden { result.additionalAgentInclusions.include(path) }
            }
        }
        return result
    }
}
