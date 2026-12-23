import Darwin
import Dispatch
import Foundation
import NeonInkCore

// MARK: - Shared Formatting Utilities

enum MarkdownEditorFormatting {
    static func posixMessage(_ code: Int32) -> String {
        if let cString = Darwin.strerror(code) {
            return String(cString: cString)
        }
        return "POSIX error \(code)"
    }

    static func mib(_ bytes: Int64, decimals: Int = 2) -> String {
        String(format: "%.\(decimals)f MiB", Double(bytes) / (1024 * 1024))
    }

    static func mib(_ bytes: Int, decimals: Int = 2) -> String {
        mib(Int64(bytes), decimals: decimals)
    }
}

// MARK: - Open & Action Outcomes

/// Reasons `MarkdownEditorSession.open(document:in:...)` refuses to open a document for editing.
public enum MarkdownEditorOpenRejection: Error, Equatable, Sendable {
    case unsupportedFormat(DocumentFormat)
    case truncatedExcerpt
    case libraryMismatch
    case invalidPath(String)
    case excludedPath(String)
    case documentFallback(DocumentFallbackReason)
    case fileTooLarge(actualBytes: Int64, limitBytes: Int)
    case invalidUTF8
    case symlinkOrNonRegularFile
    case fileMissing
    case outgoingDraftNotPersisted(String)
    case readFailed(String)

    public var userFacingMessage: String {
        switch self {
        case .unsupportedFormat(.html):
            return "HTML files are read-only and cannot be opened in the Markdown editor."
        case .unsupportedFormat(.markdown):
            return "This document format cannot be opened in the Markdown editor."
        case .truncatedExcerpt:
            return "This document was loaded as a truncated preview and cannot be edited safely."
        case .libraryMismatch:
            return "This document does not belong to the selected library."
        case .invalidPath(let reason):
            return "Cannot open document for editing: \(reason)"
        case .excludedPath(let path):
            return "Cannot edit “\(path)” because it is hidden or excluded by library settings."
        case .documentFallback(let reason):
            return reason.bannerMessage(for: .markdown)
        case .fileTooLarge(let actualBytes, let limitBytes):
            let actualMB = MarkdownEditorFormatting.mib(actualBytes)
            let limitMB = MarkdownEditorFormatting.mib(limitBytes, decimals: 0)
            return "This file exceeds the \(limitMB) Markdown editing limit (\(actualMB))."
        case .invalidUTF8:
            return "This file is not valid UTF-8 text and cannot be edited safely."
        case .symlinkOrNonRegularFile:
            return "Symbolic links and non-regular files cannot be edited directly."
        case .fileMissing:
            return "This file is no longer present on disk."
        case .outgoingDraftNotPersisted(let message):
            return message
        case .readFailed(let detail):
            return "Could not read document for editing: \(detail)"
        }
    }
}

/// Outcome of `MarkdownEditorSession.open(document:in:...)`.
public enum MarkdownEditorOpenResult: Equatable, Sendable {
    case opened(documentID: DocumentID, revision: String, hasRecoverableDraft: Bool)
    case rejected(MarkdownEditorOpenRejection)
    case superseded
}

/// Outcome of `MarkdownEditorSession.save()` or `saveAfterConflictReview()`.
public enum MarkdownEditorSaveOutcome: Equatable, Sendable {
    case saved(DocumentWriteResult)
    case noChanges
    case conflict(currentDiskRevision: String)
    case failed(String)
    case superseded
    case unavailable
}

/// Payload delivered to `MarkdownEditorSession.onSaveCompleted` after a committed disk write.
public struct MarkdownEditorSaveCompletion: Equatable, Sendable {
    public let documentID: DocumentID
    public let writeResult: DocumentWriteResult
    public let savedData: Data
    public let savedText: String
    public let encodingProfile: SourceEncodingProfile
    public let hasRemainingUnsavedChanges: Bool

    public init(
        documentID: DocumentID,
        writeResult: DocumentWriteResult,
        savedData: Data,
        savedText: String,
        encodingProfile: SourceEncodingProfile,
        hasRemainingUnsavedChanges: Bool
    ) {
        self.documentID = documentID
        self.writeResult = writeResult
        self.savedData = savedData
        self.savedText = savedText
        self.encodingProfile = encodingProfile
        self.hasRemainingUnsavedChanges = hasRemainingUnsavedChanges
    }
}

/// Payload delivered to `MarkdownEditorSession.onReturnToReader` after flushing pending draft state.
public struct MarkdownEditorReturnToReaderRequest: Equatable, Sendable {
    public let documentID: DocumentID
    public let sourceUTF16Offset: Int
    public let hasUnsavedChanges: Bool
    public let draftFlushed: Bool

    public init(
        documentID: DocumentID,
        sourceUTF16Offset: Int,
        hasUnsavedChanges: Bool,
        draftFlushed: Bool
    ) {
        self.documentID = documentID
        self.sourceUTF16Offset = max(0, sourceUTF16Offset)
        self.hasUnsavedChanges = hasUnsavedChanges
        self.draftFlushed = draftFlushed
    }
}

/// Outcome of `MarkdownEditorSession.recoverDraft()`.
public enum MarkdownEditorRecoveryOutcome: Equatable, Sendable {
    case recovered(hasConflict: Bool)
    case nothingToRecover
    case failed(String)
    case superseded
}

/// Outcome of `MarkdownEditorSession.discardDraft()`.
public enum MarkdownEditorDiscardOutcome: Equatable, Sendable {
    case discarded
    case nothingToDiscard
    case failed(String)
    case superseded
}

/// Outcome of `MarkdownEditorSession.handleExternalChange(for:currentRevision:)` / `refreshFromDisk()`.
public enum MarkdownEditorExternalRefreshOutcome: Equatable, Sendable {
    case unchanged
    case reloaded(revision: String)
    case conflictDetected(diskRevision: String)
    case fileMissing
    case failed(String)
    case ignored
}

// MARK: - Internal Off-MainActor IO & Codec Worker

typealias MarkdownEditorSaveAction = @Sendable (
    _ library: LibraryRecord,
    _ path: String,
    _ expectedRevision: String,
    _ data: Data,
    _ stateURL: URL,
    _ reauthorize: @Sendable () throws -> LibraryRecord
) throws -> DocumentWriteResult

struct DiskDocumentSnapshot: Equatable, Sendable {
    let rawData: Data
    let revision: String
    let editorText: String
    let encodingProfile: SourceEncodingProfile
    let filesystemIdentity: FilesystemIdentity?
    let modifiedAt: Date?
    let canonicalRelativePath: String
}

enum MarkdownEditorDiskSaveResult: Sendable {
    case saved(
        writeResult: DocumentWriteResult,
        savedData: Data,
        savedEditorText: String,
        savedProfile: SourceEncodingProfile,
        filesystemIdentity: FilesystemIdentity?
    )
    case conflict(
        writeConflict: DocumentWriteConflict,
        latestDiskRead: Result<DiskDocumentSnapshot, MarkdownEditorOpenRejection>
    )
    case failed(String)
}

/// Dedicated actor isolating all bounded disk reads, `SourceTextCodec` encoding/decoding,
/// SHA-256 hashing, and `HumanMarkdownSaveService.save` calls strictly off `MainActor`.
///
/// Blocking save work (`DocumentWriteFileLock` waits of up to `lockTimeoutSeconds`) is dispatched onto
/// a dedicated non-cooperative `DispatchQueue` via `withCheckedContinuation`, so reads and saves
/// safely share a single actor instance without blocking concurrent reads or starving Swift
/// concurrency's cooperative thread pool.
package actor MarkdownEditorDiskIO {
    private enum BlockingSaveOutcome: Sendable {
        case saved(DocumentWriteResult)
        case writeError(DocumentWriteError)
        case otherError(String)
    }

    let stateURL: URL
    private let blockingSaveQueue = DispatchQueue(
        label: "com.neonink.editor.blocking-save",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let singleFile: (LibraryRecord, DocumentID)?

    init(stateURL: URL, singleFile: (LibraryRecord, DocumentID)? = nil) {
        self.singleFile = singleFile
        self.stateURL = stateURL.standardizedFileURL
    }

    private func authorization(_ library: LibraryRecord, path: String) -> @Sendable () throws -> LibraryRecord {
        guard let (scope, id) = singleFile else {
            return HumanMarkdownReadService.makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
        }
        return {
            guard scope == library, id.libraryID == library.id,
                  id.relativePath.utf8.elementsEqual(path.utf8), let live = LibraryRootIdentity.capture(at: scope.rootURL), scope.rootIdentity?.matches(live) == true else {
                throw CocoaError(.fileReadNoPermission)
            }
            return scope
        }
    }

    static let defaultSaveAction: MarkdownEditorSaveAction = { library, path, expectedRevision, data, stateURL, reauthorize in
        try HumanMarkdownSaveService.save(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            data: data,
            stateURL: stateURL,
            reauthorize: reauthorize
        )
    }

    package static func validateRelativeMarkdownPath(
        _ path: String
    ) -> Result<[String], MarkdownEditorOpenRejection> {
        do {
            return .success(try HumanMarkdownReadService.validateRelativeMarkdownPath(path))
        } catch let error as DocumentWriteError {
            return .failure(mapReadError(error))
        } catch {
            return .failure(.readFailed(error.localizedDescription))
        }
    }

    /// Reads an existing regular Markdown file within `library` via `HumanMarkdownReadService`,
    /// always revalidating live library registration from `stateURL` (independent of MCP grants),
    /// stable root identity, exclusions, macOS package policy, pinned-FD containment, bounded size,
    /// canonical filename/path, and strict UTF-8 decoding.
    func readRegularMarkdownFile(
        relativePath: String,
        in library: LibraryRecord,
        maxBytes: Int
    ) -> Result<DiskDocumentSnapshot, MarkdownEditorOpenRejection> {
        if Task.isCancelled {
            return .failure(.readFailed("Read cancelled."))
        }

        let readResult: HumanMarkdownReadResult
        do {
            readResult = try HumanMarkdownReadService.read(
                library: library,
                path: relativePath,
                maxBytes: maxBytes,
                reauthorize: authorization(library, path: relativePath)
            )
        } catch let error as DocumentWriteError {
            return .failure(Self.mapReadError(error))
        } catch {
            return .failure(.readFailed(error.localizedDescription))
        }

        if Task.isCancelled {
            return .failure(.readFailed("Read cancelled."))
        }

        guard let decoded = SourceTextCodec.decode(readResult.data) else {
            return .failure(.invalidUTF8)
        }

        return .success(
            DiskDocumentSnapshot(
                rawData: readResult.data,
                revision: readResult.revision,
                editorText: decoded.editorText,
                encodingProfile: decoded.profile,
                filesystemIdentity: readResult.filesystemIdentity,
                modifiedAt: readResult.modifiedAt,
                canonicalRelativePath: readResult.canonicalRelativePath
            )
        )
    }

    /// Decodes a persisted draft's `baseRawData` strictly off `MainActor`.
    func decodeDraftBase(
        _ rawData: Data
    ) -> (editorText: String, profile: SourceEncodingProfile)? {
        SourceTextCodec.decode(rawData)
    }

    /// Encodes `editedText` with `SourceTextCodec`, reauthorizes live library registration via
    /// `PersistenceStore`, and commits atomically via `saveAction` (defaulting to
    /// `HumanMarkdownSaveService.save`) on a non-cooperative `DispatchQueue`.
    func encodeAndSave(
        library: LibraryRecord,
        relativePath: String,
        expectedRevision: String,
        editedText: String,
        referenceEditorText: String,
        referenceRawData: Data,
        referenceProfile: SourceEncodingProfile,
        maxBytes: Int,
        saveAction: @escaping MarkdownEditorSaveAction
    ) async -> MarkdownEditorDiskSaveResult {
        let encodedData = SourceTextCodec.encode(
            editedText: editedText,
            baseEditorText: referenceEditorText,
            baseRawData: referenceRawData,
            profile: referenceProfile
        )

        if encodedData.count > maxBytes {
            let actualMB = MarkdownEditorFormatting.mib(encodedData.count)
            let limitMB = MarkdownEditorFormatting.mib(maxBytes, decimals: 0)
            return .failed("Document exceeds the \(limitMB) Markdown save limit (\(actualMB)).")
        }

        guard let postSaveDecoded = SourceTextCodec.decode(encodedData) else {
            return .failed("Could not encode document as valid UTF-8.")
        }

        let standardizedStateURL = stateURL
        let reauthorize = authorization(library, path: relativePath)
        let saveQueue = blockingSaveQueue

        let blockingOutcome: BlockingSaveOutcome = await withCheckedContinuation { continuation in
            saveQueue.async {
                do {
                    let writeResult = try saveAction(
                        library,
                        relativePath,
                        expectedRevision,
                        encodedData,
                        standardizedStateURL,
                        reauthorize
                    )
                    continuation.resume(returning: .saved(writeResult))
                } catch let error as DocumentWriteError {
                    continuation.resume(returning: .writeError(error))
                } catch {
                    continuation.resume(returning: .otherError(error.localizedDescription))
                }
            }
        }

        switch blockingOutcome {
        case .saved(let writeResult):
            return .saved(
                writeResult: writeResult,
                savedData: encodedData,
                savedEditorText: postSaveDecoded.editorText,
                savedProfile: postSaveDecoded.profile,
                filesystemIdentity: writeResult.filesystemIdentity
            )
        case .writeError(let error):
            if case .conflict(let writeConflict) = error {
                let latestDiskRead = readRegularMarkdownFile(
                    relativePath: relativePath,
                    in: library,
                    maxBytes: maxBytes
                )
                return .conflict(writeConflict: writeConflict, latestDiskRead: latestDiskRead)
            }
            return .failed(Self.userFacingWriteError(error))
        case .otherError(let message):
            return .failed(message)
        }
    }

    // MARK: - Helpers

    private static func mapReadError(_ error: DocumentWriteError) -> MarkdownEditorOpenRejection {
        switch error {
        case .invalidPath(let reason):
            return .invalidPath(reason)
        case .excludedPath(let path):
            return .excludedPath(path)
        case .unsupportedFileType(let path):
            let fileExtension = (path as NSString).pathExtension
            if let format = DocumentFormat.from(fileExtension: fileExtension), format != .markdown {
                return .unsupportedFormat(format)
            }
            return .invalidPath("Only Markdown files can be edited.")
        case .symlinkNotAllowed, .invalidFileType:
            return .symlinkOrNonRegularFile
        case .fileNotFound:
            return .fileMissing
        case .inputTooLarge(let actualBytes, let limitBytes):
            return .fileTooLarge(actualBytes: Int64(actualBytes), limitBytes: limitBytes)
        case .libraryUnavailable:
            return .readFailed("This library is no longer registered or available.")
        case .rootIdentityChanged:
            return .readFailed("This library folder changed or was reconnected on disk.")
        case .ioFailure(let operation, let code):
            if operation == "path_confinement" || operation == "canonical_filename" {
                return .readFailed("Could not verify document path inside the library.")
            }
            return .readFailed(MarkdownEditorFormatting.posixMessage(code))
        case .conflict, .invalidOperation, .invalidSectionRange, .lockTimeout:
            return .readFailed(error.localizedDescription)
        }
    }

    private static func userFacingWriteError(_ error: DocumentWriteError) -> String {
        switch error {
        case .libraryUnavailable:
            return "Could not save because this library is no longer registered or available."
        case .rootIdentityChanged:
            return "Could not save because the library folder changed on disk."
        case .excludedPath(let path):
            return "Could not save “\(path)” because it is excluded by library settings."
        case .symlinkNotAllowed:
            return "Could not save because symbolic links are not allowed along the document path."
        case .fileNotFound:
            return "This file was removed on disk. Your edits are still in the editor."
        case .inputTooLarge(let actualBytes, let limitBytes):
            let actualMB = MarkdownEditorFormatting.mib(actualBytes)
            let limitMB = MarkdownEditorFormatting.mib(limitBytes, decimals: 0)
            return "Could not save because the document exceeds the \(limitMB) size limit (\(actualMB))."
        case .lockTimeout:
            return "Timed out waiting for another write to finish. Try saving again."
        case .conflict(let conflict):
            return "The file changed on disk (revision \(String(conflict.currentRevision.prefix(8)))). Review both versions before saving."
        case .ioFailure("permissions_changed", _):
            return "Permissions changed while saving. Your edits are still in the editor. Check the file’s permissions and try again."
        case .ioFailure(_, let code) where code == EACCES || code == EPERM:
            return "Your edits are still in the editor. Check write permissions for this file and its folder, then try saving again."
        case .ioFailure(_, let code) where code == EROFS:
            return "This volume is read-only. Your edits are still in the editor. Copy them to a writable location."
        case .invalidPath, .unsupportedFileType, .invalidOperation, .invalidFileType, .invalidSectionRange, .ioFailure:
            return error.localizedDescription
        }
    }
}
