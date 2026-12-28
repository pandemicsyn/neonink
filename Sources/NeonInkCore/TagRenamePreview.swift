import Darwin
import Foundation

/// One note a rename saved, with the versions it had before.
package struct RewrittenNote: Equatable, Sendable {
    package let replaced: Set<String>
    package let written: String

    package init(replaced: Set<String>, written: String) {
        self.replaced = replaced
        self.written = written
    }
}

package struct TagRenamePreview: Sendable {
    package struct Row: Identifiable, Sendable, Equatable {
        package let id: String
        package let count: Int
        package let hiddenCount: Int
        package let edits: [TagRename.LinePair]
        fileprivate let revision: String
        fileprivate let inode: UInt64
    }

    /// Left out by the library's own rules, so nobody needs to act on it.
    package struct Exclusion: Identifiable, Sendable, Equatable {
        package let id: String
        package let isFolder: Bool
    }

    package let library: LibraryRecord
    package let rename: TagRename
    package private(set) var rows = [Row]()
    /// Notes and folders that couldn't be checked or edited, with the reason.
    package private(set) var skipped = [String: String]()
    package private(set) var excluded = [Exclusion]()
    package private(set) var merge = false
    package private(set) var collections = [TagCollectionChange]()
    /// Something was left out, including excluded folders.
    package private(set) var incompleteCoverage = false
    /// Notes a collection could list were left out. Excluded folders never appear there.
    package private(set) var uncheckedNotes = false
    package private(set) var unfinished = Set<String>()
    /// A retry can omit open edits from skipped, but must still leave them alone.
    package let blocked: Set<String>
    package var leftAlone: Set<String> { blocked.union(skipped.keys).union(excluded.map(\.id)) }
    package struct Retry: Sendable {
        let paths: Set<String>
        let merge: Bool
        let incompleteCoverage: Bool
        let uncheckedNotes: Bool
        let rewritten: [DocumentID: RewrittenNote]
    }

    package func retry(_ result: LinkImpact.MoveResult) -> Retry {
        Retry(paths: Set(result.remaining).union(unfinished), merge: merge, incompleteCoverage: incompleteCoverage,
              uncheckedNotes: uncheckedNotes, rewritten: rewritten(result))
    }

    private let retryScope: Retry?
    private var revisions = [String: String]()
    private var written = [String: String]()

    /// The preview read this exact version, and applying it checks again. Notes
    /// to update don't count. Undoing back to that version restores the old tag.
    package func checked(_ path: String, revision: String) -> Bool {
        revisions[path] == revision && !rows.contains { $0.id == path }
    }

    /// The notes this rename saved, including in earlier tries.
    package func rewritten(_ result: LinkImpact.MoveResult) -> [DocumentID: RewrittenNote] {
        let remaining = Set(result.remaining)
        return rows.filter { !remaining.contains($0.id) }.reduce(into: retryScope?.rewritten ?? [:]) {
            let id = DocumentID(libraryID: library.id, relativePath: $1.id)
            $0[id] = RewrittenNote(replaced: ($0[id]?.replaced ?? []).union([$1.revision]), written: written[$1.id] ?? "")
        }
    }

    package init(library: LibraryRecord, rename: TagRename, stateURL: URL, blocked: Set<String> = [], retry: Retry? = nil,
                 searches: [SavedSearch] = [], onlyLibrary: Bool = false) throws {
        self.library = library
        self.rename = rename
        self.blocked = blocked
        retryScope = retry
        merge = retry?.merge ?? false
        try Task.checkCancellation()
        try ICloudDrive.withoutMaterializing {
            let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            defer { root.close() }
            guard library.rootIdentity != nil, ICloudDrive.current.metadata(at: library.rootURL).isLocal else { throw ItemOperationError.unavailable }
            let drafts = EditorDraftStore(stateURL: stateURL)
            let (items, initialSkipped, excluded) = try Self.inventory(library)
            var skipped = initialSkipped
            let target = MarkdownMetadata.key(rename.new)
            let vault = ObsidianSettings.isVault(root)
            for item in items where item.format == .markdown {
                try Task.checkCancellation()
                let path = item.relativePath
                do {
                    let file = try Self.read(path, library: library, root: root)
                    revisions[path] = file.revision
                    let metadata = MarkdownMetadata.extract(from: file.text)
                    if retry == nil, target != rename.old, metadata.tagPaths.contains(target) { merge = true }
                    if let retry, !retry.paths.contains(path) {
                        if metadata.tags.contains(where: { rename.replacement($0) != nil }) { uncheckedNotes = true }
                        continue
                    }
                    if blocked.contains(path) {
                        skipped[path] = "Unsaved changes or an edit in progress"
                        continue
                    }
                    guard let change = try rename.rewrite(file.text, metadata: metadata, hidesComments: vault) else { continue }
                    guard file.writable else {
                        skipped[path] = "Read-only file or folder"
                        continue
                    }
                    written[path] = DocumentRevisionHasher.sha256Hex(data: change.data)
                    try drafts.requireNoDraft(item.id)
                    rows.append(Row(id: path, count: change.count, hiddenCount: change.hiddenCount, edits: change.edits, revision: file.revision, inode: file.inode))
                } catch is EditorDraftStore.RepairDraft {
                    skipped[path] = "Unsaved changes"
                } catch is TagRename.Unsafe {
                    skipped[path] = "Check the tags or YAML header manually"
                } catch DocumentReadError.fileTooLarge {
                    skipped[path] = "Too large to edit safely"
                } catch {
                    skipped[path] = "Couldn’t read a complete UTF-8 note safely"
                }
            }
            try Task.checkCancellation()
            let beta = Set(try drafts.betaRepairPaths(rows.map(\.id), in: library.id))
            for path in beta { skipped[path] = "Unsaved changes" }
            rows.removeAll { beta.contains($0.id) }
            self.skipped = skipped
            self.excluded = excluded.sorted { $0.id < $1.id }
            uncheckedNotes = uncheckedNotes || retry?.uncheckedNotes == true || !skipped.isEmpty || !blocked.isEmpty
            if let retry {
                unfinished = retry.paths.subtracting(rows.map(\.id)).filter { skipped[$0] != nil || revisions[$0] == nil }
                for path in unfinished where skipped[path] == nil { self.skipped[path] = "No longer available" }
                if !unfinished.isEmpty { uncheckedNotes = true }
            }
            incompleteCoverage = uncheckedNotes || retry?.incompleteCoverage == true || !excluded.isEmpty
            let gap: String? = if !onlyLibrary {
                "Other libraries may still use #\(rename.old)."
            } else if uncheckedNotes {
                "Notes that weren’t checked may still use #\(rename.old)."
            } else {
                incompleteCoverage ? "Excluded items may still use #\(rename.old)." : nil
            }
            collections = searches.compactMap {
                TagCollectionChange($0, rename: rename, library: library.id, allLibrariesGap: gap)
            }
            rows.sort { $0.id < $1.id }
        }
    }

    private static func inventory(_ library: LibraryRecord) throws -> ([DocumentItem], [String: String], [Exclusion]) {
        var skipped = [String: String]()
        var excluded = [Exclusion]()
        let listing = LibraryFileSystem.scanLibrary(library) { url, path, info, isExcluded in
            guard info.isDirectory == true || DocumentFormat.from(fileExtension: (path as NSString).pathExtension) == .markdown else { return false }
            if isExcluded {
                excluded.append(Exclusion(id: path, isFolder: info.isDirectory == true))
                return false
            }
            let status = ICloudDrive.current.metadata(at: url)
            if ICloudDrive.logicalName(forPlaceholder: url.lastPathComponent) != nil || status.needsDownload {
                skipped[path] = "Not downloaded from iCloud"
                return false
            }
            guard status.isLocal else {
                skipped[path] = "Unavailable"
                return false
            }
            return true
        }
        try Task.checkCancellation()
        let items = try listing.get()
        return (items, skipped, excluded)
    }

    /// Only needed after writing notes for an All Libraries filter. Compare
    /// bytes against the approved inventory, allowing exactly our own writes.
    package func stillCoversLibrary() throws -> Bool {
        try ICloudDrive.withoutMaterializing {
            let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            defer { root.close() }
            let (items, skipped, excluded) = try Self.inventory(library)
            guard skipped.isEmpty, excluded.isEmpty else { return false }
            var expected = revisions
            for row in rows { expected[row.id] = written[row.id] }
            for item in items where item.format == .markdown {
                let path = item.relativePath
                guard let revision = expected.removeValue(forKey: path),
                      try Self.read(path, library: library, root: root).revision == revision else { return false }
            }
            return expected.isEmpty
        }
    }

    private static func read(_ path: String, library: LibraryRecord, root: PinnedFileAccess.PinnedRoot) throws
        -> (text: String, revision: String, inode: UInt64, writable: Bool) {
        var info = stat()
        guard fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
              info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0 else { throw ItemOperationError.changed }
        let document = try PinnedFileAccess.readRawUnderPinnedRoot(
            pinnedRoot: root, library: library, path: path, components: path.unicodeScalars.split(separator: "/").map(String.init),
            format: .markdown, maxBytes: DocumentWriteLimits.default.maxInputBytes
        )
        guard document.path == path, let text = String(data: document.data, encoding: .utf8),
              text.utf8.elementsEqual(document.data), !text.utf8.contains(0) else { throw ItemOperationError.changed }
        let url = library.rootURL.appendingPathComponent(path)
        let writable = info.st_mode & 0o222 != 0 && FileManager.default.isWritableFile(atPath: url.path)
            && FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
        return (text, document.revision, info.st_ino, writable)
    }

    /// Read a listed note again to show all of it. It must still be the version in this preview.
    package func fullNote(_ path: String) throws -> (before: String, after: String) {
        guard let row = rows.first(where: { $0.id == path }) else { throw Stale(path: path) }
        return try ICloudDrive.withoutMaterializing {
            let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            defer { root.close() }
            guard let file = try? Self.read(path, library: library, root: root), file.revision == row.revision,
                  let change = try? rename.rewrite(file.text, metadata: .extract(from: file.text)) else { throw Stale(path: path) }
            return (file.text, String(decoding: change.data, as: UTF8.self))
        }
    }

    package struct Stale: LocalizedError {
        let path: String?
        var reason: String?
        package var errorDescription: String? {
            let subject = path.map { "“\($0)”" } ?? "This library"
            if let reason { return "\(subject) — \(reason). Nothing was saved. Preview the changes again." }
            return "\(subject) changed. Nothing was saved. Preview the changes again."
        }
    }

    private struct VaultChanged: Error {}

    package func apply(stateURL: URL, openNote: String?, beforeWrite: (String) throws -> Void = { _ in }) throws -> LinkImpact.MoveResult {
        try ICloudDrive.withoutMaterializing {
            let fresh = try Self(library: library, rename: rename, stateURL: stateURL, blocked: blocked, retry: retryScope)
            guard revisions == fresh.revisions, rows == fresh.rows, skipped == fresh.skipped, excluded == fresh.excluded else {
                let path = Set(revisions.keys).union(fresh.revisions.keys).sorted().first { revisions[$0] != fresh.revisions[$0] }
                throw Stale(path: path ?? rows.first { !fresh.rows.contains($0) }?.id)
            }
            let root = try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity)
            defer { root.close() }
            let drafts = EditorDraftStore(stateURL: stateURL)
            let authorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
            var result = LinkImpact.MoveResult()
            for (index, row) in rows.enumerated() {
                do {
                    try Task.checkCancellation()
                    try beforeWrite(row.id)
                    try Task.checkCancellation()
                    let vault = ObsidianSettings.isVault(root)
                    let file = try Self.read(row.id, library: library, root: root)
                    guard file.revision == row.revision, file.inode == row.inode, file.writable,
                          let change = try rename.rewrite(file.text, metadata: .extract(from: file.text), hidesComments: vault) else { throw ItemOperationError.changed }
                    guard change.hiddenCount == row.hiddenCount else { throw VaultChanged() }
                    let write = try HumanMarkdownSaveService.save(library: library, path: row.id, expectedRevision: row.revision,
                                                                  data: change.data, stateURL: stateURL) {
                        try Task.checkCancellation()
                        let live = try authorize()
                        guard ObsidianSettings.isVault(root) == vault else { throw VaultChanged() }
                        guard live.rootIdentity == library.rootIdentity, live.rootPath == library.rootPath,
                              live.exclusions == library.exclusions, live.pendingReviewReset == nil else { throw ItemOperationError.changed }
                        try drafts.requireNoDraft(DocumentID(libraryID: library.id, relativePath: row.id))
                        var info = stat()
                        guard fstatat(root.fd, row.id, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
                              info.st_ino == row.inode, info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0 else { throw ItemOperationError.changed }
                        return live
                    }
                    if row.id == openNote { result.openNote = (write, change.data) }
                } catch {
                    if error is VaultChanged || error is CancellationError || Task.isCancelled {
                        let reason = error is VaultChanged ? "Vault settings changed" : "Cancelled before saving"
                        if index == 0 {
                            if error is VaultChanged { throw Stale(path: row.id, reason: reason) }
                            throw CancellationError()
                        }
                        for pending in rows[index...] {
                            result.remaining.append(pending.id)
                            result.failureReasons[pending.id] = reason
                        }
                        break
                    }
                    if index == 0 { throw Stale(path: row.id, reason: LinkImpact.remainingReason(for: error)) }
                    result.remaining.append(row.id)
                    result.failureReasons[row.id] = LinkImpact.remainingReason(for: error)
                }
            }
            return result
        }
    }
}
