import Darwin
import Foundation

/// Compare identities, not spellings. Both ends of a link can move together.
package struct LinkImpact: Sendable {
    package enum Kind: Int, CaseIterable, Sendable {
        case broken, changed, unchanged
    }

    package struct SkippedItem: Encodable, Identifiable, Equatable, Sendable {
        package enum Reason: String, Encodable, Equatable, Sendable {
            case notDownloaded
            case tooLarge
            case incompleteMarkdown
            case unreadable
            case unavailable
        }

        package var id: String { path }
        package let path: String
        package let reason: Reason
    }

    package struct Row: Identifiable, Sendable {
        package let id: Int
        package let source: String
        package let link: String
        package let before: [String]
        package let after: [String]
        package let kind: Kind
        package let replacement: String?
        package let targetPath: String?
        fileprivate let href: String
        fileprivate let order: Int
    }

    package let plan: LibraryItemPlan
    package let rows: [Row]
    package let skippedItems: [SkippedItem]
    package let checkedDocumentCount: Int
    package var sourceRevision: String? { inventory.revisions[plan.source] }
    var caseSensitive: Bool { inventory.caseSensitive }
    private let inventory: Inventory
    private let maxBytes: Int

    private struct Inventory: Equatable, Sendable {
        var attachments = Set<String>()
        var documents = Set<String>()
        var inodes = [String: UInt64]()
        var revisions = [String: String]()
        var skippedReasons = [String: SkippedItem.Reason]()
        var caseSensitive = true

        private enum ReadResult: Sendable {
            case checked(revision: String, aliases: [String], links: [String]?)
            case skipped(SkippedItem.Reason)
        }

        init(_ library: LibraryRecord, maxBytes: Int, collect: ((String, [String], [String]?) -> Void)? = nil) throws {
            let root = try PinnedFileAccess.openPinnedRoot(for: library)
            defer { root.close() }
            guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: root.fd) else { throw ItemOperationError.changed }
            caseSensitive = root.isCaseSensitiveVolume
            var files = Set<String>()
            var reasons = [String: SkippedItem.Reason]()
            var identities = [String: UInt64]()
            let exclusions = LibraryFileSystem.normalizedExclusions(library.exclusions)
            let items = try LibraryFileSystem.scanLibrary(library) { url, path, info, excluded in
                guard !excluded, !PinnedFileAccess.isPathExcluded(
                    relativePath: path, normalizedExclusions: exclusions, isCaseSensitiveVolume: root.isCaseSensitiveVolume,
                    isDirectory: info.isDirectory == true
                ) else { return false }
                guard ICloudDrive.logicalName(forPlaceholder: url.lastPathComponent) == nil else {
                    reasons[path] = .notDownloaded
                    return false
                }
                let cloudMetadata = ICloudDrive.current.metadata(at: url)
                guard cloudMetadata.isLocal else {
                    reasons[path] = cloudMetadata.needsDownload ? .notDownloaded : .unavailable
                    return false
                }
                var metadata = stat()
                guard fstatat(root.fd, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0 else {
                    reasons[path] = .unavailable
                    return false
                }
                guard metadata.st_flags & UInt32(SF_DATALESS) == 0 else {
                    reasons[path] = .notDownloaded
                    return false
                }
                if info.isRegularFile == true {
                    if DocumentFormat.from(fileExtension: url.pathExtension) == nil { files.insert(path) }
                    else if metadata.st_nlink == 1 { identities[path] = metadata.st_ino }
                }
                return true
            }.get()
            attachments = files
            inodes = identities
            skippedReasons = reasons
            // The synchronous batches join before the pinned root closes. Workers
            // retain only parsed references and hashes, never a batch of source text.
            let preview = collect != nil
            try SearchDocumentBatches.process(items, serial: false) { item -> ReadResult in
                let path = item.relativePath
                do {
                    let document = try PinnedFileAccess.readRawUnderPinnedRoot(
                        pinnedRoot: root, library: library, path: path, components: path.unicodeScalars.split(separator: "/").map(String.init),
                        format: item.format, maxBytes: maxBytes
                    )
                    guard document.path == path, let text = String(data: document.data, encoding: .utf8) else {
                        return .skipped(.unreadable)
                    }
                    guard preview else { return .checked(revision: document.revision, aliases: [], links: []) }
                    let markdown = item.format == .markdown
                    let parsed = markdown ? MarkdownMetadata.parse(text, includeInlineTags: false) : nil
                    let links = markdown && !text.utf8.contains(91) ? [] : LinkImpact.bodyLinks(parsed?.body ?? text, markdown: markdown)
                    return .checked(revision: document.revision, aliases: parsed?.metadata.aliases ?? [], links: links)
                } catch DocumentReadError.fileTooLarge {
                    return .skipped(.tooLarge)
                } catch {
                    return .skipped(.unreadable)
                }
            } write: { item, result in
                let path = item.relativePath
                documents.insert(path)
                switch result {
                case let .checked(revision, aliases, links):
                    revisions[path] = revision
                    collect?(path, aliases, links)
                case .skipped(let reason):
                    skippedReasons[path] = reason
                }
            }
        }
    }

    private static func read(_ path: String, _ library: LibraryRecord) -> String? {
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: path))
        guard let data = context.file(path, readLimit: DocumentWriteLimits.default.maxInputBytes)?.data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private struct Resolver {
        let wiki: WikiIndex
        let attachments: WikiIndex
        let documents: [String: String]
        let caseSensitive: Bool
        let library: LibraryRecord

        init(_ inventory: Inventory, aliases: [String: [String]], library: LibraryRecord, mapping: [String: String]) {
            func moved(_ path: String) -> String { mapping[path] ?? path }
            self.library = library
            caseSensitive = inventory.caseSensitive
            let paths = inventory.documents.map(moved)
            documents = Dictionary((paths + inventory.attachments.map(moved)).map { (inventory.caseSensitive ? $0 : $0.lowercased(), $0) }, uniquingKeysWith: { _, _ in "" })
            wiki = WikiIndex(paths: paths, aliases: Dictionary(aliases.map { (moved($0.key), $0.value) }, uniquingKeysWith: +))
            attachments = WikiIndex(paths: inventory.attachments.map(moved))
        }

        func targets(_ link: WikiLink, _ path: String) -> [String] {
            let notes = wiki.targets(link, from: path)
            return notes.isEmpty ? attachments.targets(link, from: path) : notes
        }

        func candidates(_ href: String, _ path: String) -> [String] {
            let source = DocumentID(libraryID: library.id, relativePath: path)
            return SearchLinkResolver.candidateTargets(forHref: href, from: source, in: library, includeSelf: true, includeAssets: true)
        }

        func document(_ candidate: String) -> String? {
            documents[caseSensitive ? candidate : candidate.lowercased()]
        }

        func targets(_ candidates: [String]) -> [String] {
            candidates.compactMap(document).filter { !$0.isEmpty }.sorted()
        }
    }

    private static func links(_ source: String, markdown: Bool) -> [String]? {
        bodyLinks(markdown ? MarkdownMetadata.body(from: source) : source, markdown: markdown)
    }

    private static func bodyLinks(_ source: String, markdown: Bool) -> [String]? {
        var links = [String]()
        if markdown {
            let result = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "", includeImages: true) { links.append($0) }
            guard !result.incompleteMarkdown else { return nil }
        } else {
            _ = HTMLRecordExtractor.extract(source: source, fallbackTitle: "", includeImages: true) { links.append($0) }
        }
        return links
    }

    package init(plan: LibraryItemPlan, maxBytes: Int = DocumentWriteLimits.default.maxInputBytes) throws {
        self.maxBytes = maxBytes
        guard plan.action == .move else { throw ItemOperationError.invalid(.other) }
        self.plan = plan
        var aliases = [String: [String]]()
        var references = [String: [String]]()
        // Parsing is preview-only. Keep revisions for stale checks under the move lock.
        var incomplete = [SkippedItem]()
        let inventory = try Inventory(plan.library, maxBytes: maxBytes) { path, names, links in
            if !names.isEmpty { aliases[path] = names }
            guard let links else {
                incomplete.append(SkippedItem(path: path, reason: .incompleteMarkdown))
                return
            }
            if !links.isEmpty { references[path] = links }
        }
        self.inventory = inventory
        skippedItems = (incomplete + inventory.skippedReasons.map { SkippedItem(path: $0.key, reason: $0.value) }).sorted { $0.path < $1.path }
        checkedDocumentCount = inventory.revisions.count - incomplete.count
        let mapping = plan.mapping
        let old = Resolver(inventory, aliases: aliases, library: plan.library, mapping: [:])
        let new = Resolver(inventory, aliases: aliases, library: plan.library, mapping: mapping)
        var rows = [Row]()
        for source in references.keys.sorted() {
            try Task.checkCancellation()
            let destination = mapping[source] ?? source
            let sourceID = DocumentID(libraryID: plan.library.id, relativePath: source)
            let links = references[source] ?? []
            var original: String?
            for (order, href) in links.enumerated() {
                let wiki = WikiLink.decode(href)
                let before: [String]
                let after: [String]
                if let wiki {
                    before = old.targets(wiki, source)
                    after = new.targets(wiki, destination)
                } else {
                    // A scanned document has an explicit extension. Skip only
                    // a single, stationary match in both case-aware inventories.
                    if source == destination,
                       let known = SearchLinkResolver.scannedTarget(href, from: sourceID, in: inventory.documents),
                       mapping[known] == nil, old.document(known) == known, new.document(known) == known { continue }
                    // Only moving the source can change the candidate paths.
                    // Always check both inventories, even for missing targets.
                    let candidates = old.candidates(href, source)
                    before = old.targets(candidates)
                    after = new.targets(source == destination ? candidates : new.candidates(href, destination))
                }
                let expected = before.map { mapping[$0] ?? $0 }.sorted()
                let same = expected == after
                guard !same || expected != before else { continue }
                var replacement: String?
                var targetPath: String?
                // Replacing a moved file's inode before reconciliation can detach its
                // drafts and review history. Only repair stationary referring notes.
                if !same, before.count == 1, after.count <= 1, let target = expected.first,
                   source == destination, skippedItems.isEmpty, wiki == nil, inventory.inodes[source] != nil,
                   mapping[before[0]] == target, inventory.inodes[before[0]] != nil,
                   case .libraryDocument(let actual, _) = LibraryFileSystem.resolveLink(href: href, from: sourceID, in: plan.library),
                   old.document(actual.relativePath) == before[0],
                   DocumentFormat.from(fileExtension: (source as NSString).pathExtension) == .markdown,
                   let encoded = (href.hasPrefix("/") ? "/" + target : Self.relativePath(to: target, from: source)).addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))) {
                    let suffix = href.drop { $0 != "#" && $0 != "?" }
                    let proposed = encoded + String(suffix)
                    if original == nil { original = Self.read(source, plan.library) }
                    if let original, new.targets(new.candidates(proposed, destination)) == expected,
                       let range = Self.range(href, in: original) {
                        var checked = links
                        checked[order] = proposed
                        let candidate = original.replacingCharacters(in: range, with: proposed)
                        if candidate.utf8.count <= maxBytes,
                           Self.links(candidate, markdown: true) == checked {
                            replacement = proposed
                            targetPath = target
                        }
                    }
                }
                rows.append(Row(id: rows.count, source: source, link: wiki?.raw ?? href, before: before, after: after,
                                kind: same ? .unchanged : after.isEmpty ? .broken : .changed,
                                replacement: replacement, targetPath: targetPath, href: href, order: order))
            }
        }
        self.rows = rows
    }

    /// Deterministic inventory for checking a preview across requests. The
    /// full inventory, including skipped paths, stays on this Mac.
    struct PreviewInventory: Encodable {
        let inodes: [String: UInt64]
        let revisions: [String: String]
        let attachments: [String]
        let skipped: [SkippedItem]
    }

    var previewInventory: PreviewInventory {
        PreviewInventory(inodes: inventory.inodes, revisions: inventory.revisions,
                         attachments: inventory.attachments.sorted(), skipped: skippedItems)
    }

    private static func relativePath(to target: String, from source: String) -> String {
        var directory = source.unicodeScalars.split(separator: "/").dropLast()
        var components = target.unicodeScalars.split(separator: "/")[...]
        while let first = directory.first, let next = components.first, first.elementsEqual(next) {
            directory = directory.dropFirst()
            components = components.dropFirst()
        }
        return String(repeating: "../", count: directory.count) + components.map(String.init).joined(separator: "/")
    }

    private static func range(_ href: String, in source: String) -> Range<String.Index>? {
        let literal = "](" + href + ")"
        guard let match = source.range(of: literal, options: .literal),
              source[match].utf8.elementsEqual(literal.utf8),
              source[match.upperBound...].range(of: literal, options: .literal) == nil else { return nil }
        let start = source.utf8.index(match.lowerBound, offsetBy: 2)
        let end = source.utf8.index(before: match.upperBound)
        guard start.samePosition(in: source) != nil, end.samePosition(in: source) != nil else { return nil }
        return start..<end
    }

    package func selected(_ ids: Set<Int>) -> [String: [Row]] {
        Dictionary(grouping: rows.filter { ids.contains($0.id) && $0.replacement != nil }, by: \.source)
    }

    private func edited(_ path: String, rows: [Row]) throws -> Data {
        guard let text = Self.read(path, plan.library), DocumentRevisionHasher.sha256Hex(data: Data(text.utf8)) == inventory.revisions[path] else { throw ItemOperationError.changed }
        guard var expected = Self.links(text, markdown: true) else { throw ItemOperationError.changed }
        var result = text
        for row in rows.reversed() {
            guard let replacement = row.replacement, expected.indices.contains(row.order), expected[row.order] == row.href,
                  let range = Self.range(row.href, in: result) else { throw ItemOperationError.changed }
            result.replaceSubrange(range, with: replacement)
            expected[row.order] = replacement
        }
        // Prove the edit changed exactly the selected parser destinations. This
        // also rejects literal examples that merely resemble a reference link.
        guard Self.links(result, markdown: true) == expected, result.utf8.count <= maxBytes else { throw ItemOperationError.changed }
        return Data(result.utf8)
    }

    private func verify(_ path: String, original: String) throws {
        let root = try PinnedFileAccess.openPinnedRoot(for: plan.library, expectedRootIdentity: plan.library.rootIdentity)
        defer { root.close() }
        var info = stat()
        let status = try ICloudDrive.withoutMaterializing {
            fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)
        }
        guard status == 0,
              info.st_ino == inventory.inodes[original], info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              let format = DocumentFormat.from(fileExtension: (path as NSString).pathExtension) else {
            throw ItemOperationError.changed
        }
        // Use the same pinned reader as the inventory. An empty note is valid
        // even though it wouldn't qualify as a displayable wiki attachment.
        let current = try PinnedFileAccess.readRawUnderPinnedRoot(
            pinnedRoot: root, library: plan.library, path: path,
            components: path.unicodeScalars.split(separator: "/").map(String.init), format: format, maxBytes: maxBytes
        )
        guard current.path == path, current.revision == inventory.revisions[original] else { throw ItemOperationError.changed }
    }

    package struct StalePreview: LocalizedError, Sendable {
        package let path: String
        package var errorDescription: String? { "“\(path)” changed. Nothing moved. Check the links again and reselect any updates." }
    }

    /// Catch conflicts in selected edits while the sheet is still open. The
    /// complete inventory is always checked inside the exclusive mutation lock.
    package func preflightRepairs(_ paths: Set<String>) throws {
        for path in paths.sorted() {
            try Task.checkCancellation()
            do { try verify(path, original: path) }
            catch { throw StalePreview(path: path) }
        }
    }

    package func validate() throws {
        let current = try Inventory(plan.library, maxBytes: maxBytes)
        guard current != inventory else { return }
        let paths = inventory.documents.union(current.documents)
        let changed = paths.first { inventory.revisions[$0] != current.revisions[$0] || inventory.inodes[$0] != current.inodes[$0] }
        throw StalePreview(path: changed ?? plan.library.displayName)
    }

    /// Keep the exact save receipt for the open note only. A folder move can
    /// repair many other files, which the writer hasn't necessarily read.
    package struct MoveResult: Sendable {
        package var remaining: [String] = []
        package var failureReasons: [String: String] = [:]
        package var openNote: (write: DocumentWriteResult, data: Data)?
        package var savedRepairs: [(path: String, revision: String)] = []
    }

    static func remainingReason(for error: Error) -> String {
        if error is EditorDraftStore.RepairDraft {
            return "Has unsaved changes"
        }
        if case ItemOperationError.changed = error {
            return "Changed on disk"
        }
        if case ItemOperationError.unavailable = error {
            return "Couldn’t save (check file permissions)"
        }
        if let writeError = error as? DocumentWriteError {
            switch writeError {
            case .conflict:
                return "Changed on disk"
            case .fileNotFound:
                return "File is no longer at this path"
            case .inputTooLarge:
                return "File is too large to update automatically"
            case .ioFailure(_, let code) where code == EACCES || code == EPERM || code == EROFS:
                return "Couldn’t save (check file permissions)"
            default:
                break
            }
        }
        return error.localizedDescription
    }

    /// Once rename succeeds, return remaining paths on failure. Never roll back
    /// over a concurrent edit or report a committed move as an unsuccessful one.
    package func execute(_ ids: Set<Int>, stateURL: URL, openNote: String? = nil) throws -> MoveResult {
        try execute(ids, stateURL: stateURL, openNote: openNote, afterMove: {})
    }

    struct AgentChecks: Sendable {
        let reauthorize: @Sendable () throws -> LibraryRecord
        let willMove: @Sendable () throws -> Void
        let didMove: @Sendable () -> Void
        let didRepair: @Sendable (DocumentWriteResult) -> Void
    }

    func execute(
        _ ids: Set<Int>, stateURL: URL, openNote: String? = nil,
        agent: AgentChecks? = nil, afterMove: () throws -> Void
    ) throws -> MoveResult {
        let drafts = EditorDraftStore(stateURL: stateURL)
        let repairs = selected(ids)
        let paths = repairs.keys.sorted()
        if !paths.isEmpty {
            try drafts.checkBetaRepairs(paths, in: plan.library.id)
            for path in paths {
                do { _ = try edited(path, rows: repairs[path] ?? []) }
                catch ItemOperationError.changed { throw StalePreview(path: path) }
                try drafts.requireNoDraft(DocumentID(libraryID: plan.library.id, relativePath: path))
            }
        }
        let authorize = agent?.reauthorize ?? HumanMarkdownReadService.makeStateReauthorizer(libraryID: plan.library.id, stateURL: stateURL)
        let mapping = plan.mapping
        _ = try plan.commit(stateURL: stateURL, trashDirectory: nil, beforeMove: {
            try validate()
            let live = try authorize()
            guard live.rootPath == plan.library.rootPath, live.rootIdentity == plan.library.rootIdentity,
                  live.exclusions == plan.library.exclusions else { throw ItemOperationError.changed }
            for path in paths {
                try verify(path, original: path)
                try drafts.requireNoDraft(DocumentID(libraryID: live.id, relativePath: path))
            }
            if let agent {
                try agent.willMove()
                try verify(plan.source, original: plan.source)
            }
        }, didMove: { agent?.didMove() })
        do { try afterMove() } catch {
            let reason = Self.remainingReason(for: error)
            return MoveResult(
                remaining: paths,
                failureReasons: Dictionary(uniqueKeysWithValues: paths.map { ($0, reason) })
            )
        }
        var result = MoveResult()
        for path in paths {
            do {
                let edits = repairs[path] ?? []
                let source = DocumentID(libraryID: plan.library.id, relativePath: path)
                for row in edits {
                    guard let href = row.replacement,
                          case .libraryDocument(let target, _) = LibraryFileSystem.resolveLink(href: href, from: source, in: plan.library),
                          target.relativePath == mapping[row.before[0]] else { throw ItemOperationError.changed }
                }
                let data = try edited(path, rows: edits)
                let checkRepair: @Sendable () throws -> LibraryRecord = {
                    let live = try authorize()
                    try drafts.requireNoDraft(source)
                    for original in Set(edits.map { $0.before[0] }) {
                        guard let moved = mapping[original] else { throw ItemOperationError.changed }
                        try verify(moved, original: original)
                    }
                    try verify(path, original: path)
                    return live
                }
                var hooks = DocumentWriteHooks.none
                if let agent {
                    hooks.beforeAtomicRename = { _ = try checkRepair() }
                    hooks.afterCommit = agent.didRepair
                }
                let write = try HumanMarkdownSaveService.saveInternal(
                    library: plan.library, path: path, expectedRevision: inventory.revisions[path] ?? "",
                    data: data, stateURL: stateURL, limits: .default, hooks: hooks, reauthorize: checkRepair
                )
                if agent != nil { result.savedRepairs.append((write.path, write.revision)) }
                if path == openNote { result.openNote = (write, data) }
            } catch {
                result.remaining.append(path)
                result.failureReasons[path] = Self.remainingReason(for: error)
            }
        }
        return result
    }
}

package extension EditorDraftStore {
    internal nonisolated func checkBetaRepairs(_ paths: [String], in library: UUID) throws {
        if let path = try betaRepairPaths(paths, in: library).first { throw RepairDraft(path: path) }
    }

    internal nonisolated func betaRepairPaths(_ paths: [String], in library: UUID) throws -> [String] {
        guard paths.contains(where: Self.mayHaveBetaSlot),
              case .opened(let fd) = Self.openSafeDirectory(atPath: draftsDirectoryURL.path) else { return [] }
        defer { close(fd) }
        let index = try betaSlotIndex(for: library, inDirectoryFD: fd)
        return paths.filter { index[DocumentID(libraryID: library, relativePath: $0)] != nil }
    }

    internal nonisolated func requireNoDraft(_ id: DocumentID) throws {
        switch Self.openSafeDirectory(atPath: draftsDirectoryURL.path) {
        case .missing: return
        case .opened(let fd):
            defer { close(fd) }
            var info = stat()
            // Migration moves beta → NFC. Check the destination last to avoid missing a concurrent move.
            for name in Array(Self.betaSlots(for: id)) + [Self.draftFileName(for: id)] {
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) < 0, errno == ENOENT else {
                    throw RepairDraft(path: id.relativePath)
                }
            }
        default: throw RepairDraft(path: id.relativePath)
        }
    }

    func checkLinkRepairs(_ paths: Set<String>, in library: UUID) throws {
        try ensureDraftRecovery()
        for path in paths {
            guard case .missing = inspectDraftMetadata(for: DocumentID(libraryID: library, relativePath: path)) else { throw RepairDraft(path: path) }
        }
    }

    internal struct RepairDraft: LocalizedError {
        let path: String
        var errorDescription: String? { "Check unsaved changes in “\(path)” before updating its links, or uncheck that link." }
    }
}
