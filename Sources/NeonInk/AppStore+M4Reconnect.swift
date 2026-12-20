import Darwin
import Foundation
import NeonInkCore

enum M4ReconnectDecision: Equatable {
    case allowed(candidateIdentity: LibraryRootIdentity?)
    case blocked(message: String)
}

enum M4RootGuardContext: Equatable, Sendable {
    case reconnect
    case automaticSnapshot
    case mcpGrant
    case documentLoad
}

enum M4RootGuardDecision: Equatable {
    case allowed(candidateIdentity: LibraryRootIdentity?, didReplaceRoot: Bool)
    case blocked(message: String)
}

enum M4LibraryDataPresence: Equatable {
    case none
    case present
    case unverifiable(reason: String)
}

@MainActor
extension AppStore {
    /// Populates missing `rootIdentity` values in memory on launch for libraries whose folders are
    /// currently reachable on disk, without writing `state.json` or scanning any M4 stores.
    func captureMissingLibraryRootIdentitiesInMemory() {
        for index in libraries.indices where libraries[index].rootIdentity == nil {
            libraries[index].rootIdentity = LibraryRootIdentity.captureInitialIdentity(for: libraries[index])
        }
    }

    /// Evaluates whether `library` may safely reconnect to `candidateURL`.
    ///
    /// - Reconnecting to the same real moved directory (verified by stable directory identity or
    ///   legacy file-ID bookmark resolution) is always allowed without reading M4 stores.
    /// - Reconnecting to a different or unverifiable directory is allowed ONLY when the library is
    ///   verified to have no existing M4 notes, shared comments, review baselines/approvals,
    ///   editor drafts, or active editor/review work; otherwise fails closed so M4 data is neither
    ///   exposed under an unrelated root nor purged as missing.
    func evaluateM4ReconnectGuard(
        for library: LibraryRecord,
        candidateURL: URL
    ) -> M4ReconnectDecision {
        switch evaluateM4RootGuard(for: library, candidateURL: candidateURL, context: .reconnect) {
        case .allowed(let candidateIdentity, _):
            return .allowed(candidateIdentity: candidateIdentity)
        case .blocked(let message):
            return .blocked(message: message)
        }
    }

    /// Evaluates whether `candidateURL` may safely be used as the root for `library` across
    /// explicit reconnect, automatic snapshot/relaunch, non-`.off` MCP sharing grants, and
    /// document loading.
    ///
    /// - Happy path: when `candidateURL` matches the library's bound `LibraryRootIdentity`,
    ///   returns `.allowed(..., didReplaceRoot: false)` immediately without reading M4 stores.
    /// - Mismatched or unverifiable root: checks all M4 durable stores and active editor/review
    ///   work. When verified free of M4 state, distinguishes positively known replaced roots
    ///   (`.mismatched` -> `didReplaceRoot: true`) from unbound legacy roots (`.unverifiable` ->
    ///   `didReplaceRoot: false`) so legacy moves preserve baseline and active selection while
    ///   binding the newly captured identity. Any M4 state or unverifiable store fails closed.
    func evaluateM4RootGuard(
        for library: LibraryRecord,
        candidateURL: URL,
        context: M4RootGuardContext
    ) -> M4RootGuardDecision {
        let (match, candidateIdentity) = LibraryRootIdentity.evaluateReconnect(
            for: library,
            candidateURL: candidateURL
        )

        if case .matched(let verifiedIdentity) = match {
            return .allowed(candidateIdentity: verifiedIdentity, didReplaceRoot: false)
        }

        switch inspectM4LibraryDataPresence(for: library.id) {
        case .none:
            let didReplaceRoot: Bool
            switch match {
            case .mismatched:
                didReplaceRoot = true
            case .matched, .unverifiable:
                didReplaceRoot = false
            }
            return .allowed(
                candidateIdentity: candidateIdentity,
                didReplaceRoot: didReplaceRoot
            )

        case .present:
            switch match {
            case .mismatched:
                return .blocked(
                    message: Self.mismatchedRootBlockedMessage(for: library, context: context)
                )
            case .unverifiable:
                return .blocked(
                    message: Self.unverifiableRootBlockedMessage(for: library, context: context)
                )
            case .matched(let verifiedIdentity):
                return .allowed(candidateIdentity: verifiedIdentity, didReplaceRoot: false)
            }

        case .unverifiable:
            return .blocked(
                message: Self.unverifiableStoreBlockedMessage(for: library, context: context)
            )
        }
    }

    private static func mismatchedRootBlockedMessage(
        for library: LibraryRecord,
        context: M4RootGuardContext
    ) -> String {
        switch context {
        case .reconnect:
            return "Could not reconnect “\(library.displayName)” because the selected folder is a different directory and this library has local notes, comments, review history, or drafts. Pick the original folder, or add this folder as its own library."
        case .automaticSnapshot:
            return "Paused “\(library.displayName)” because the folder at its saved path is a different directory and this library has local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        case .mcpGrant:
            return "Could not share “\(library.displayName)” because the folder at its saved path is a different directory and this library has local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        case .documentLoad:
            return "Could not open “\(library.displayName)” because the folder at its saved path is a different directory and this library has local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        }
    }

    private static func unverifiableRootBlockedMessage(
        for library: LibraryRecord,
        context: M4RootGuardContext
    ) -> String {
        switch context {
        case .reconnect:
            return "Could not reconnect “\(library.displayName)” because Neon Ink could not verify that the selected folder is the original directory for its local notes, comments, review history, or drafts. Pick the original folder, or add this folder as its own library."
        case .automaticSnapshot:
            return "Paused “\(library.displayName)” because Neon Ink could not verify that the folder at its saved path is the original directory for its local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        case .mcpGrant:
            return "Could not share “\(library.displayName)” because Neon Ink could not verify that the folder at its saved path is the original directory for its local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        case .documentLoad:
            return "Could not open “\(library.displayName)” because Neon Ink could not verify that the folder at its saved path is the original directory for its local notes, comments, review history, or drafts. Restore or reconnect the original folder, or add this folder as its own library."
        }
    }

    private static func unverifiableStoreBlockedMessage(
        for library: LibraryRecord,
        context: M4RootGuardContext
    ) -> String {
        switch context {
        case .reconnect:
            return "Could not reconnect “\(library.displayName)” to a different folder because its local review or draft storage could not be verified. Pick the original folder, or add this folder as its own library."
        case .automaticSnapshot:
            return "Paused “\(library.displayName)” because the folder at its saved path changed and its local review or draft storage could not be verified. Restore or reconnect the original folder, or add this folder as its own library."
        case .mcpGrant:
            return "Could not share “\(library.displayName)” because the folder at its saved path changed and its local review or draft storage could not be verified. Restore or reconnect the original folder, or add this folder as its own library."
        case .documentLoad:
            return "Could not open “\(library.displayName)” because the folder at its saved path changed and its local review or draft storage could not be verified. Restore or reconnect the original folder, or add this folder as its own library."
        }
    }

    func inspectM4LibraryDataPresence(for libraryID: UUID) -> M4LibraryDataPresence {
        if sourceEditor.libraryRemovalBlocker(for: libraryID) != nil {
            return .present
        }

        if currentDocumentID?.libraryID == libraryID,
           documentReview.state.operations.hasInFlightOperations {
            return .present
        }

        let revisionStateURL = revisionReviewStore?.storeFileURL
            ?? persistence.fileURL.standardizedFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("RevisionReview", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
            .standardizedFileURL

        if revisionReviewStore == nil && revisionReviewStoreErrorMessage != nil {
            return .unverifiable(reason: "Revision review store could not be opened.")
        }

        let privateNotesPresence = M4ReconnectStoreInspector.inspectAnnotationStore(
            fileURL: privateNoteStore.storageFileURL,
            collectionKey: "notes",
            libraryID: libraryID
        )
        if privateNotesPresence != .none {
            return privateNotesPresence
        }

        let sharedCommentsPresence = M4ReconnectStoreInspector.inspectAnnotationStore(
            fileURL: sharedCommentStore.storageFileURL,
            collectionKey: "threads",
            libraryID: libraryID
        )
        if sharedCommentsPresence != .none {
            return sharedCommentsPresence
        }

        let revisionPresence = M4ReconnectStoreInspector.inspectRevisionReviewStore(
            fileURL: revisionStateURL,
            libraryID: libraryID
        )
        if revisionPresence != .none {
            return revisionPresence
        }

        let draftsPresence = M4ReconnectStoreInspector.inspectEditorDraftsDirectory(
            directoryURL: editorDraftStore.draftsDirectoryURL,
            libraryID: libraryID
        )
        if draftsPresence != .none {
            return draftsPresence
        }

        return .none
    }
}

private enum M4ReconnectStoreInspector {
    private static let supportedSchemaVersion = 1

    private enum RawFileReadResult {
        case missing
        case loaded(Data)
        case unverifiable(String)
    }

    private struct AnnotationEntryProbe: Decodable {
        let documentID: DocumentID
    }

    private struct PrivateNotesProbe: Decodable {
        let schemaVersion: Int
        let notes: [AnnotationEntryProbe]
    }

    private struct SharedThreadsProbe: Decodable {
        let schemaVersion: Int
        let threads: [AnnotationEntryProbe]
    }

    private struct RevisionReviewProbe: Decodable {
        struct DocumentEntry: Decodable {
            let documentID: DocumentID
        }

        struct LibraryEntry: Decodable {
            let libraryID: UUID
            let documents: [String: DocumentEntry]
        }

        let schemaVersion: Int
        let libraries: [String: LibraryEntry]
    }

    static func inspectAnnotationStore(
        fileURL: URL,
        collectionKey: String,
        libraryID: UUID
    ) -> M4LibraryDataPresence {
        let storeDirectory = fileURL.deletingLastPathComponent()
        let annotationsRoot = storeDirectory.deletingLastPathComponent()
        switch readRegularStoreFileIfExists(
            at: fileURL,
            requiredDirectories: [annotationsRoot, storeDirectory],
            maxBytes: AnnotationLimits.maxStorageFileBytes
        ) {
        case .missing:
            return .none
        case .unverifiable(let reason):
            return .unverifiable(reason: reason)
        case .loaded(let data):
            guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  isValidSchemaVersion(rawObject["schemaVersion"], expected: supportedSchemaVersion),
                  rawObject[collectionKey] is [Any] else {
                return .unverifiable(reason: "Invalid annotation storage header.")
            }

            let decoder = JSONDecoder()
            if collectionKey == "notes" {
                guard let decoded = try? decoder.decode(PrivateNotesProbe.self, from: data),
                      decoded.schemaVersion == supportedSchemaVersion else {
                    return .unverifiable(reason: "Could not decode private notes storage.")
                }
                return decoded.notes.contains(where: { $0.documentID.libraryID == libraryID }) ? .present : .none
            } else {
                guard let decoded = try? decoder.decode(SharedThreadsProbe.self, from: data),
                      decoded.schemaVersion == supportedSchemaVersion else {
                    return .unverifiable(reason: "Could not decode shared comments storage.")
                }
                return decoded.threads.contains(where: { $0.documentID.libraryID == libraryID }) ? .present : .none
            }
        }
    }

    static func inspectRevisionReviewStore(
        fileURL: URL,
        libraryID: UUID
    ) -> M4LibraryDataPresence {
        let storageDirectory = fileURL.deletingLastPathComponent()
        switch readRegularStoreFileIfExists(
            at: fileURL,
            requiredDirectories: [storageDirectory],
            maxBytes: AnnotationLimits.maxStorageFileBytes
        ) {
        case .missing:
            return .none
        case .unverifiable(let reason):
            return .unverifiable(reason: reason)
        case .loaded(let data):
            guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  isValidSchemaVersion(rawObject["schemaVersion"], expected: supportedSchemaVersion),
                  rawObject["libraries"] is [String: Any] else {
                return .unverifiable(reason: "Invalid revision review storage header.")
            }

            guard let decoded = try? JSONDecoder().decode(RevisionReviewProbe.self, from: data),
                  decoded.schemaVersion == supportedSchemaVersion else {
                return .unverifiable(reason: "Could not decode revision review storage.")
            }

            for (rawKey, entry) in decoded.libraries {
                guard !entry.documents.isEmpty else { continue }
                let keyMatches = rawKey.caseInsensitiveCompare(libraryID.uuidString) == .orderedSame
                if keyMatches || entry.libraryID == libraryID
                    || entry.documents.values.contains(where: { $0.documentID.libraryID == libraryID }) {
                    return .present
                }
            }
            return .none
        }
    }

    static func inspectEditorDraftsDirectory(
        directoryURL: URL,
        libraryID: UUID
    ) -> M4LibraryDataPresence {
        var st = stat()
        if Darwin.lstat(directoryURL.path, &st) != 0 {
            let lstatErrno = errno
            if lstatErrno == ENOENT {
                return .none
            }
            return .unverifiable(reason: "Could not inspect editor drafts directory.")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return .unverifiable(reason: "Editor drafts storage path is not a directory.")
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
        } catch {
            return .unverifiable(reason: "Could not list editor drafts directory.")
        }

        let prefix = "\(libraryID.uuidString.lowercased())."
        for entry in entries {
            guard entry.hasSuffix(".draft.json"), !entry.hasPrefix(".") else {
                continue
            }
            if entry.lowercased().hasPrefix(prefix) {
                return .present
            }
        }
        return .none
    }

    private static func readRegularStoreFileIfExists(
        at fileURL: URL,
        requiredDirectories: [URL],
        maxBytes: Int
    ) -> RawFileReadResult {
        for dirURL in requiredDirectories {
            var dirStat = stat()
            if Darwin.lstat(dirURL.path, &dirStat) != 0 {
                let lstatErrno = errno
                if lstatErrno == ENOENT {
                    return .missing
                }
                return .unverifiable("Could not stat M4 storage directory.")
            }
            guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                return .unverifiable("M4 storage directory is not a regular directory.")
            }
        }

        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let openErrno = errno
            if openErrno == ENOENT {
                return .missing
            }
            return .unverifiable("Could not open M4 storage file.")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return .unverifiable("Could not stat M4 storage file.")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(maxBytes) else {
            return .unverifiable("M4 storage file is not a valid regular file.")
        }

        var data = Data()
        if st.st_size > 0 {
            data.reserveCapacity(Int(st.st_size))
        }

        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.read(fd, baseAddress, rawBuffer.count)
            }
            if bytesRead < 0 {
                let readErrno = errno
                if readErrno == EINTR {
                    continue
                }
                return .unverifiable("Failed reading M4 storage file.")
            }
            if bytesRead == 0 {
                break
            }
            if data.count + bytesRead > maxBytes {
                return .unverifiable("M4 storage file exceeds size limit.")
            }
            data.append(contentsOf: buffer[0..<bytesRead])
        }

        return .loaded(data)
    }

    private static func isValidSchemaVersion(_ rawValue: Any?, expected: Int) -> Bool {
        guard let versionNumber = rawValue as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.doubleValue == Double(expected),
              versionNumber.intValue == expected else {
            return false
        }
        return true
    }
}
