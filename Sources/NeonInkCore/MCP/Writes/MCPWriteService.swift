import Foundation

/// Safe, atomic, revision-checked write service for Neon Ink's MCP server.
///
/// Write contract:
/// - `expectedRevision == nil`, `sectionID == nil`: create-only (Markdown or HTML, never clobbers).
/// - `expectedRevision != nil`, `sectionID != nil`: Markdown section replacement including heading,
///   preserving all untouched bytes verbatim and preserving line endings.
/// - `expectedRevision != nil`, `sectionID == nil`: complete HTML document replacement only.
///
/// Delegates pinned-descriptor verification, outside-library `MCPWriteFileLock` serialization,
/// three-gate reauthorization, and atomic staging/rename to `PinnedDocumentWriteTransaction`.
public enum MCPWriteService {
    private static let maxSectionIDBytes = 1024

    /// Returns the outside-library lock directory derived from the app `stateURL`.
    public static func lockDirectoryURL(stateURL: URL) -> URL {
        MCPWriteLockDirectory.lockDirectoryURL(stateURL: stateURL)
    }

    /// Applies or previews a write using the default outside-library lock directory and safety limits.
    public static func apply(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        try apply(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            content: content,
            sectionID: sectionID,
            preview: preview,
            stateURL: nil,
            limits: .default,
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    /// Applies or previews a write with explicit outside-library `stateURL` and `limits`.
    public static func apply(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits = .default,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        try apply(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            content: content,
            sectionID: sectionID,
            preview: preview,
            stateURL: stateURL,
            limits: limits,
            beforeAtomicRename: nil,
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    package static func apply(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits = .default,
        beforeAtomicRename: (@Sendable () throws -> Void)?,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        try applyInternal(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            content: content,
            sectionID: sectionID,
            preview: preview,
            stateURL: stateURL,
            limits: limits,
            hooks: MCPWriteHooks(beforeAtomicRename: beforeAtomicRename),
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    static func applyInternal(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits,
        hooks: MCPWriteHooks,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        // 1. Pure in-memory MCP contract validation (zero library metadata or filesystem touches).
        let contentByteCount = content.utf8.count
        if contentByteCount > limits.maxInputBytes {
            throw MCPWriteError.inputTooLarge(actualBytes: contentByteCount, limitBytes: limits.maxInputBytes)
        }

        let target = try MCPWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        let operation = try validateContract(
            format: target.format,
            expectedRevision: expectedRevision,
            sectionID: sectionID
        )

        let plan: PinnedDocumentWritePlan
        if let expectedRevision {
            plan = .replaceExisting(
                expectedRevision: expectedRevision,
                operation: operation,
                inputByteCount: contentByteCount
            )
        } else {
            plan = .create(proposedBytes: Data(content.utf8))
        }

        return try PinnedDocumentWriteTransaction.execute(
            library: library,
            target: target,
            plan: plan,
            transformExisting: { existingData in
                switch operation {
                case .replaceSection:
                    guard let sectionID else {
                        throw MCPWriteError.invalidOperation(reason: "Markdown edits require section_id.")
                    }
                    let range = try resolveSection(existingData, sectionID)
                    return try MCPWriteContentBuilder.buildMarkdownSectionReplacement(
                        existingData: existingData,
                        sectionRange: range,
                        sectionID: sectionID,
                        replacementContent: content
                    )
                case .replaceDocument:
                    return MCPWriteContentBuilder.buildHTMLReplacement(
                        existingData: existingData,
                        replacementContent: content
                    )
                case .create:
                    throw MCPWriteError.invalidOperation(reason: "Creation cannot replace an existing document.")
                }
            },
            preview: preview,
            stateURL: stateURL,
            limits: limits,
            hooks: hooks,
            validatePinnedRoot: { original, active, fd in
                guard PinnedRootIdentityGuard.matchesBoundRootIdentity(original.rootIdentity, pinnedRootFD: fd),
                      PinnedRootIdentityGuard.matchesBoundRootIdentity(active.rootIdentity, pinnedRootFD: fd) else {
                    throw DocumentWriteError.rootIdentityChanged(libraryID: original.id)
                }
            },
            reauthorize: reauthorize
        )
    }

    // MARK: - MCP Contract Validation

    private static func validateContract(
        format: DocumentFormat,
        expectedRevision: String?,
        sectionID: String?
    ) throws -> MCPWriteOperation {
        if let sectionID {
            guard !sectionID.isEmpty else {
                throw MCPWriteError.invalidOperation(reason: "section_id must not be empty when provided.")
            }
            guard sectionID.utf8.count <= maxSectionIDBytes else {
                throw MCPWriteError.invalidOperation(reason: "section_id exceeds maximum length.")
            }
        }

        guard let expectedRevision else {
            if sectionID != nil {
                throw MCPWriteError.invalidOperation(
                    reason: "section_id cannot be specified when creating a new document (expected_revision is nil)."
                )
            }
            return .create
        }

        guard !expectedRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPWriteError.invalidOperation(reason: "expected_revision must not be empty for edits.")
        }

        switch format {
        case .markdown:
            guard sectionID != nil else {
                throw MCPWriteError.invalidOperation(
                    reason: "Markdown edits require section_id; full-file replacement is only supported for HTML."
                )
            }
            return .replaceSection

        case .html:
            guard sectionID == nil else {
                throw MCPWriteError.invalidOperation(
                    reason: "HTML edits replace the complete document and must not specify section_id."
                )
            }
            return .replaceDocument
        }
    }
}
