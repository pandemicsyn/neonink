import Darwin
import Foundation

/// A single, existing Markdown note. Preparation is read-only. Only the
/// workspace can run the commit, after checking its live editor and history.
package struct MCPDocumentMovePlan: Sendable {
    package let request: MCPMoveDocumentRequest
    package let impact: LinkImpact
    package let previewID: String
    package let changes: [MCPMoveDocumentResponse.LinkChange]
    private let repairIDs: Set<Int>
    package let paths: Set<String>
    private let stateURL: URL
    private let queue: MCPReviewQueue
    private let reauthorize: @Sendable () throws -> LibraryRecord

    /// Rebuild this on commit. Only the digest leaves the app, and changing
    /// the grant, either directory or any input to the link scan invalidates it.
    private struct Proposal: Encodable {
        let scope: LibraryScopeID
        let sharingID: UUID
        let source: String
        let destination: String
        let sourceParent: LibraryRootIdentity?
        let destinationParent: LibraryRootIdentity?
        let inventory: LinkImpact.PreviewInventory
        let changes: [MCPMoveDocumentResponse.LinkChange]
    }

    package init(
        request: MCPMoveDocumentRequest, library: LibraryRecord, sharingID: UUID, limits: MCPInputLimits,
        stateURL: URL, queue: MCPReviewQueue, reauthorize: @escaping @Sendable () throws -> LibraryRecord
    ) throws {
        guard request.libraryID == library.id, request.path != request.destinationPath,
              !request.destinationPath.unicodeScalars.contains(":"),
              request.path.utf8.count <= limits.maxPathBytes, request.destinationPath.utf8.count <= limits.maxPathBytes else {
            throw MCPToolExecutionError(code: .invalidPath, message: "Choose a different relative path in the same library.")
        }
        guard DocumentRevisionHasher.isValidRevision(request.expectedRevision), request.preview || request.previewID != nil else {
            throw MCPToolExecutionError(code: .invalidArguments, message: "Use the saved revision and include preview_id when committing.")
        }
        let maxBytes = min(limits.maxContentBytes, DocumentWriteLimits.default.maxInputBytes)
        let document = try MCPReadService.readDocument(
            library: library, path: request.path, expectedRevision: request.expectedRevision, maxBytes: maxBytes
        )
        guard document.path == request.path else {
            throw MCPToolExecutionError(code: .invalidPath, message: "Use the exact path returned by get_metadata.")
        }
        try Self.checkPaths([request.path, request.destinationPath], destination: request.destinationPath, in: library)
        let plan = try LibraryItemPlan(
            library: library, source: request.path, action: .move, destination: request.destinationPath, requireDocument: true
        )
        let impact = try LinkImpact(plan: plan, maxBytes: maxBytes)
        guard impact.sourceRevision == request.expectedRevision else { throw ItemOperationError.changed }

        // Never truncate a proposal and then write changes the client couldn't inspect.
        let affected = impact.rows.filter { $0.kind != .unchanged }
        guard affected.count <= limits.maxBacklinksLimit, affected.allSatisfy({
            $0.source.utf8.count <= limits.maxPathBytes && $0.link.utf8.count <= 4096 && ($0.replacement?.utf8.count ?? 0) <= 4096
        }) else {
            throw MCPToolExecutionError(code: .payloadTooLarge, message: "The link preview is too large. Move this note in Neon Ink.")
        }
        let changes = affected.map {
            MCPMoveDocumentResponse.LinkChange(
                path: $0.source, link: $0.link, effect: $0.kind == .broken ? .broken : .changed, replacement: $0.replacement
            )
        }
        let proposal = Proposal(
            scope: LibraryScopeID(library), sharingID: sharingID, source: request.path, destination: request.destinationPath,
            sourceParent: plan.sourceParentIdentity, destinationParent: plan.parentIdentity,
            inventory: impact.previewInventory, changes: changes
        )
        let previewID = try DocumentRevisionHasher.sha256Hex(data: MCPJSONCodec.encodeCompact(proposal))
        if !request.preview {
            guard request.previewID == previewID else { throw ItemOperationError.changed }
            guard request.allowUnrepairedLinks || (impact.skippedItems.isEmpty && changes.allSatisfy { $0.replacement != nil }) else {
                throw MCPToolExecutionError(
                    code: .conflict,
                    message: "Some links need attention. Check the preview and only pass allow_unrepaired_links if the user accepts the risk."
                )
            }
        }
        let repairIDs = Set(affected.compactMap { $0.replacement == nil ? nil : $0.id })
        let repairPaths = Set(impact.selected(repairIDs).keys)
        let paths = repairPaths.union([request.path, request.destinationPath])
        try Self.checkPaths(repairPaths, destination: request.destinationPath, in: library)
        try Self.checkDrafts(paths, in: library.id, stateURL: stateURL)
        try queue.withNoPendingReviews(libraryID: library.id, paths: paths, preview: true) {}

        self.request = request
        self.impact = impact
        self.previewID = previewID
        self.changes = changes
        self.repairIDs = repairIDs
        self.paths = paths
        self.stateURL = stateURL
        self.queue = queue
        self.reauthorize = reauthorize
    }

    /// Check the write scope on both sides before inspecting the destination.
    /// Parent directories must already exist, even on a preview.
    private static func checkPaths(_ paths: Set<String>, destination: String, in library: LibraryRecord) throws {
        guard !paths.isEmpty else { return }
        let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
        defer { root.close() }
        for path in paths.sorted() {
            let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
            guard target.format == .markdown else {
                throw MCPToolExecutionError(code: .unsupportedFormat, message: "Move a Markdown note and keep its extension.")
            }
            try DocumentWritePathGuard.enforceExclusions(
                relativePath: path, components: target.components, exclusions: library.exclusions,
                caseInsensitive: !root.isCaseSensitiveVolume
            )
            guard let parent = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: root.fd, target: target, createMissing: false, stopOnMissingForPreview: false
            ) else { throw ItemOperationError.unavailable }
            defer { parent.close() }
            guard faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else { throw ItemOperationError.unavailable }
            if path == destination { continue } // The native plan also handles case-only renames.
            guard try DocumentWritePathGuard.inspectLeaf(
                in: parent.fd, fileName: target.fileName, relativePath: path
            ) == .regularFile else { throw ItemOperationError.changed }
            var info = stat()
            guard fstatat(parent.fd, target.fileName, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_nlink == 1, info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
                  faccessat(parent.fd, target.fileName, W_OK, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw ItemOperationError.unavailable
            }
        }
    }

    private static func checkDrafts(_ paths: Set<String>, in library: UUID, stateURL: URL) throws {
        let drafts = EditorDraftStore(stateURL: stateURL)
        try drafts.checkBetaRepairs(Array(paths), in: library)
        for path in paths {
            try drafts.requireNoDraft(DocumentID(libraryID: library, relativePath: path))
        }
    }

    package func commit(source: DocumentSnapshot, checkWorkspace: @escaping @Sendable () throws -> Void) throws -> LinkImpact.MoveResult {
        let library = impact.plan.library
        guard !request.preview, source.id == DocumentID(libraryID: library.id, relativePath: request.path),
              source.revision == request.expectedRevision else { throw ItemOperationError.changed }
        let edits = AgentEditStore(stateURL: stateURL)
        let gates = LinkImpact.AgentChecks(
            reauthorize: {
                try checkWorkspace()
                return try reauthorize()
            },
            willMove: {
                try Self.checkPaths(paths, destination: request.destinationPath, in: library)
                try Self.checkDrafts(paths, in: library.id, stateURL: stateURL)
                try checkWorkspace()
                _ = try reauthorize()
            },
            didMove: { try? edits.appendMove(request, source: source, in: library) },
            didRepair: { try? edits.append($0, in: library, metadata: request.meta) }
        )
        return try queue.withNoPendingReviews(libraryID: library.id, paths: paths, preview: false) {
            try impact.execute(repairIDs, stateURL: stateURL, agent: gates, afterMove: {})
        }
    }
}
