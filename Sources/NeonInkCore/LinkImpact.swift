import Darwin
import Foundation

/// Compare identities, not spellings. Both ends of a link can move together.
package struct LinkImpact: Sendable {
    package enum Kind: Int, CaseIterable, Sendable {
        case broken, changed, unchanged
    }

    package struct SkippedItem: Identifiable, Equatable, Sendable {
        package enum Reason: Equatable, Sendable {
            case notDownloaded
            case tooLarge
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
    package let skipped: [String]
    package let skippedItems: [SkippedItem]
    package let checkedDocumentCount: Int
    private let inventory: Inventory

    private struct Inventory: Equatable, Sendable {
        var attachments = Set<String>()
        var documents = Set<String>()
        var inodes = [String: UInt64]()
        var revisions = [String: String]()
        var unavailable = Set<String>()
        var skippedReasons = [String: SkippedItem.Reason]()
        var caseSensitive = true

        init(_ library: LibraryRecord, collect: (DocumentItem, String) -> Void) throws {
            let root = try PinnedFileAccess.openPinnedRoot(for: library)
            defer { root.close() }
            guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: root.fd) else { throw ItemOperationError.changed }
            caseSensitive = root.isCaseSensitiveVolume
            var files = Set<String>()
            var skipped = Set<String>()
            var reasons = [String: SkippedItem.Reason]()
            var identities = [String: UInt64]()
            let items = try LibraryFileSystem.scanLibrary(library) { url, path, info, excluded in
                guard !excluded else { return false }
                let placeholder = ICloudDrive.logicalName(forPlaceholder: url.lastPathComponent) != nil
                let cloudMetadata = ICloudDrive.current.metadata(at: url)
                guard !placeholder, cloudMetadata.isLocal else {
                    skipped.insert(path)
                    reasons[path] = (placeholder || cloudMetadata.needsDownload) ? .notDownloaded : .unavailable
                    return false
                }
                var metadata = stat()
                guard fstatat(root.fd, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0 else {
                    skipped.insert(path)
                    reasons[path] = .unavailable
                    return false
                }
                guard metadata.st_flags & UInt32(SF_DATALESS) == 0 else {
                    skipped.insert(path)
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
            unavailable = skipped
            skippedReasons = reasons
            for item in items {
                try Task.checkCancellation()
                let path = item.relativePath
                documents.insert(path)
                do {
                    let document = try PinnedFileAccess.readRawUnderPinnedRoot(
                        pinnedRoot: root, library: library, path: path, components: path.unicodeScalars.split(separator: "/").map(String.init),
                        format: item.format, maxBytes: DocumentWriteLimits.default.maxInputBytes
                    )
                    guard document.path == path, let text = String(data: document.data, encoding: .utf8) else {
                        unavailable.insert(path)
                        skippedReasons[path] = .unreadable
                        continue
                    }
                    revisions[path] = document.revision
                    collect(item, text)
                } catch DocumentReadError.fileTooLarge {
                    unavailable.insert(path)
                    skippedReasons[path] = .tooLarge
                } catch {
                    unavailable.insert(path)
                    skippedReasons[path] = .unreadable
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

        func targets(_ href: String, _ path: String) -> [String] {
            if let link = WikiLink.decode(href) {
                let notes = wiki.targets(link, from: path)
                return notes.isEmpty ? attachments.targets(link, from: path) : notes
            }
            let source = DocumentID(libraryID: library.id, relativePath: path)
            return SearchLinkResolver.candidateTargets(forHref: href, from: source, in: library, includeSelf: true, includeAssets: true)
                .compactMap { documents[caseSensitive ? $0 : $0.lowercased()] }.filter { !$0.isEmpty }.sorted()
        }
    }

    private static func links(_ source: String, markdown: Bool) -> [String] {
        var links = [String]()
        if markdown {
            _ = MarkdownRecordExtractor.extract(source: MarkdownMetadata.body(from: source), fallbackTitle: "", includeImages: true) { links.append($0) }
        } else {
            _ = HTMLRecordExtractor.extract(source: source, fallbackTitle: "", includeImages: true) { links.append($0) }
        }
        return links
    }

    package init(plan: LibraryItemPlan) throws {
        guard plan.action == .move else { throw ItemOperationError.invalid(.other) }
        self.plan = plan
        var aliases = [String: [String]]()
        var references = [String: [String]]()
        let inventory = try Inventory(plan.library) { item, text in
            if item.format == .markdown, text.utf8.prefix(6).contains(45) {
                let names = MarkdownMetadata.parse(text).metadata.aliases
                if !names.isEmpty { aliases[item.relativePath] = names }
            }
            guard text.utf8.contains(91) || item.format == .html else { return }
            let links = Self.links(text, markdown: item.format == .markdown)
            if !links.isEmpty { references[item.relativePath] = links }
        }
        self.inventory = inventory
        skipped = inventory.unavailable.sorted()
        skippedItems = skipped.map { SkippedItem(path: $0, reason: inventory.skippedReasons[$0] ?? .unavailable) }
        checkedDocumentCount = inventory.revisions.count
        let mapping = plan.mapping
        let old = Resolver(inventory, aliases: aliases, library: plan.library, mapping: [:])
        let new = Resolver(inventory, aliases: aliases, library: plan.library, mapping: mapping)
        var rows = [Row]()
        for source in references.keys.sorted() {
            try Task.checkCancellation()
            let destination = mapping[source] ?? source
            let links = references[source] ?? []
            var original: String?
            for (order, href) in links.enumerated() {
                let before = old.targets(href, source)
                let after = new.targets(href, destination)
                let expected = before.map { mapping[$0] ?? $0 }.sorted()
                let same = expected == after
                guard !same || expected != before else { continue }
                let wiki = WikiLink.decode(href)
                var replacement: String?
                var targetPath: String?
                // Replacing a moved file's inode before reconciliation can detach its
                // drafts and review history. Only repair stationary referring notes.
                if !same, before.count == 1, after.count <= 1, let target = expected.first,
                   source == destination, skipped.isEmpty, wiki == nil, inventory.inodes[source] != nil,
                   mapping[before[0]] == target, inventory.inodes[before[0]] != nil,
                   case .libraryDocument(let actual, _) = LibraryFileSystem.resolveLink(href: href, from: DocumentID(libraryID: plan.library.id, relativePath: source), in: plan.library),
                   old.documents[old.caseSensitive ? actual.relativePath : actual.relativePath.lowercased()] == before[0],
                   DocumentFormat.from(fileExtension: (source as NSString).pathExtension) == .markdown,
                   let encoded = (href.hasPrefix("/") ? "/" + target : Self.relativePath(to: target, from: source)).addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/"))) {
                    let suffix = href.drop { $0 != "#" && $0 != "?" }
                    let proposed = encoded + String(suffix)
                    if original == nil { original = Self.read(source, plan.library) }
                    if let original, new.targets(proposed, destination) == expected,
                       let range = Self.range(href, in: original) {
                        var checked = links
                        checked[order] = proposed
                        let candidate = original.replacingCharacters(in: range, with: proposed)
                        if candidate.utf8.count <= DocumentWriteLimits.default.maxInputBytes,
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
        guard let text = Self.read(path, plan.library), SearchRecord.contentRevision(for: text) == inventory.revisions[path] else { throw ItemOperationError.changed }
        var expected = Self.links(text, markdown: true)
        var result = text
        for row in rows.reversed() {
            guard let replacement = row.replacement, expected.indices.contains(row.order), expected[row.order] == row.href,
                  let range = Self.range(row.href, in: result) else { throw ItemOperationError.changed }
            result.replaceSubrange(range, with: replacement)
            expected[row.order] = replacement
        }
        // Prove the edit changed exactly the selected parser destinations. This
        // also rejects literal examples that merely resemble a reference link.
        guard Self.links(result, markdown: true) == expected, result.utf8.count <= DocumentWriteLimits.default.maxInputBytes else { throw ItemOperationError.changed }
        return Data(result.utf8)
    }

    private func verify(_ path: String, original: String) throws {
        let root = try PinnedFileAccess.openPinnedRoot(for: plan.library, expectedRootIdentity: plan.library.rootIdentity)
        defer { root.close() }
        var info = stat()
        guard fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
              info.st_ino == inventory.inodes[original], info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              let text = Self.read(path, plan.library), SearchRecord.contentRevision(for: text) == inventory.revisions[original] else {
            throw ItemOperationError.changed
        }
    }

    package struct StalePreview: LocalizedError, Sendable {
        package let path: String
        package var errorDescription: String? { "“\(path)” changed. Nothing moved. Check the links again and reselect any updates." }
    }

    package func validate() throws {
        let current = try Inventory(plan.library, collect: { _, _ in })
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
    }

    private static func remainingReason(for error: Error) -> String {
        if error is EditorDraftStore.RepairDraft {
            return "Has an unsaved draft"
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

    func execute(_ ids: Set<Int>, stateURL: URL, openNote: String? = nil, afterMove: () throws -> Void) throws -> MoveResult {
        let drafts = EditorDraftStore(stateURL: stateURL)
        let repairs = selected(ids)
        let paths = repairs.keys.sorted()
        if !paths.isEmpty {
            for path in paths {
                _ = try edited(path, rows: repairs[path] ?? [])
                try drafts.requireNoDraft(DocumentID(libraryID: plan.library.id, relativePath: path))
            }
        }
        let authorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: plan.library.id, stateURL: stateURL)
        let mapping = plan.mapping
        _ = try plan.commit(stateURL: stateURL, trashDirectory: nil) {
            try validate()
            let live = try authorize()
            guard live.rootPath == plan.library.rootPath, live.rootIdentity == plan.library.rootIdentity,
                  live.exclusions == plan.library.exclusions else { throw ItemOperationError.changed }
            for path in paths {
                try verify(path, original: path)
                try drafts.requireNoDraft(DocumentID(libraryID: live.id, relativePath: path))
            }
        }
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
                let write = try HumanMarkdownSaveService.save(library: plan.library, path: path, expectedRevision: inventory.revisions[path] ?? "",
                                                              data: data, stateURL: stateURL) {
                    let live = try authorize()
                    try drafts.requireNoDraft(source)
                    try verify(path, original: path)
                    for edit in edits {
                        let original = edit.before[0]
                        guard let moved = mapping[original] else { throw ItemOperationError.changed }
                        try verify(moved, original: original)
                    }
                    return live
                }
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
    fileprivate nonisolated func requireNoDraft(_ id: DocumentID) throws {
        switch Self.openSafeDirectory(atPath: draftsDirectoryURL.path) {
        case .missing: return
        case .opened(let fd):
            defer { close(fd) }
            var info = stat()
            guard fstatat(fd, Self.draftFileName(for: id), &info, AT_SYMLINK_NOFOLLOW) < 0, errno == ENOENT else {
                throw RepairDraft(path: id.relativePath)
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

    fileprivate struct RepairDraft: LocalizedError {
        let path: String
        var errorDescription: String? { "Check the draft in “\(path)” before updating its links, or uncheck that link." }
    }
}
