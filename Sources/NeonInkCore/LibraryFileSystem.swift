import Darwin
import Foundation

public enum LibraryScanError: Error, LocalizedError, Equatable, Sendable {
    case folderUnavailable(String)
    case notADirectory(String)
    case unreadable(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .folderUnavailable(let path):
            return "Folder is unavailable: \(path)"
        case .notADirectory(let path):
            return "Selected path is not a folder: \(path)"
        case .unreadable(let path):
            return "Cannot read folder: \(path)"
        case .cancelled:
            return "Library scan was cancelled."
        }
    }
}

public enum ResolvedLink: Equatable, Sendable {
    case internalAnchor(fragment: String)
    case libraryDocument(DocumentID, fragment: String?)
    case ambiguous([DocumentID], fragment: String?)
    case external(URL)
    case missing(path: String)
    case blocked(reason: String)
}

package extension LibraryFileSystem {
    /// Split at filesystem separators even when a slash and the following
    /// combining mark form one Swift Character. Keep empty components for validation.
    static func pathComponents(_ path: String) -> [String] {
        path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    /// Match a slash-terminated directory prefix. A combining mark in the
    /// next name can share the slash's Swift Character, so slice at the byte boundary.
    static func pathSuffix(_ path: String, afterFolderPrefix prefix: String) -> Substring? {
        func suffix(_ path: String, _ prefix: String) -> Substring? {
            guard path.utf8.starts(with: prefix.utf8) else { return nil }
            let start = path.utf8.index(path.startIndex, offsetBy: prefix.utf8.count)
            return path[start...]
        }
        if let exact = suffix(path, prefix) { return exact }
        if let first = path.utf8.first, let expected = prefix.utf8.first,
           first < 128, expected < 128, first != expected { return nil }
        return suffix(path.precomposedStringWithCanonicalMapping, prefix.precomposedStringWithCanonicalMapping)
    }
}

public extension LibraryFileSystem {
    static func filesystemIdentity(of url: URL) -> FilesystemIdentity? {
        let canonical = canonicalDirectoryURL(for: url)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory,
              let sysNum = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
              let fileNum = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else {
            return nil
        }
        return FilesystemIdentity(systemNumber: sysNum, fileNumber: fileNum)
    }

    /// Returns the filesystem identity (device + inode) for a regular file without following a leaf symlink.
    static func fileIdentity(of url: URL) -> FilesystemIdentity? {
        let standardized = url.standardizedFileURL
        let canonicalParent = canonicalDirectoryURL(for: standardized.deletingLastPathComponent())
        let canonicalFile = canonicalParent.appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        var st = stat()
        guard lstat(canonicalFile.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
    }

    /// Normalizes library exclusion patterns (trimming whitespace, leading `./`, and leading/trailing slashes).
    static func normalizedExclusions(_ exclusions: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in exclusions {
            var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.unicodeScalars.starts(with: "./".unicodeScalars) {
                trimmed = String(trimmed.unicodeScalars.dropFirst(2))
            }
            trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty, trimmed != ".", seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    internal static func hasWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?") || pattern.contains("[")
    }

    /// fnmatch sees the original UTF-8 bytes, even for canonically equivalent globs.
    internal static func sameExclusions(_ saved: [String]?, _ current: [String]) -> Bool {
        saved?.elementsEqual(current) { $0.utf8.elementsEqual($1.utf8) } == true
    }

    /// Compile once when checking many paths in the same library. Most scopes
    /// contain only literal names. Leave glob and subpath semantics to the scanner.
    internal struct ExclusionRules: Sendable {
        private var names = Set<String>()
        private var patterns: [String] = []

        init(_ exclusions: [String]) {
            for rule in normalizedExclusions(exclusions) {
                if rule.unicodeScalars.contains("/") || hasWildcard(rule) {
                    patterns.append(rule)
                } else {
                    names.insert(rule)
                }
            }
        }

        func excludes(_ path: String) -> Bool {
            // A leading combining mark can share a Character with the slash.
            for part in path.unicodeScalars.split(separator: "/") {
                if part.first == "." || names.contains(String(part)) { return true }
            }
            return !patterns.isEmpty && isPathExcluded(relativePath: path, normalizedExclusions: patterns)
        }
    }

    /// Returns true if `relativePath` (relative to a library root) should be excluded under hidden-path
    /// rules or `exclusions` (supports component names, relative subpath prefixes, and shell globs).
    static func isPathExcluded(
        relativePath: String,
        exclusions: [String],
        isDirectory: Bool = false
    ) -> Bool {
        isPathExcluded(
            relativePath: relativePath,
            normalizedExclusions: normalizedExclusions(exclusions),
            isDirectory: isDirectory
        )
    }

    internal static func isPathExcluded(
        relativePath: String,
        normalizedExclusions: [String],
        isDirectory: Bool = false
    ) -> Bool {
        let cleaned = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { return false }

        // A combining mark may share a Swift Character with a separator.
        let components = cleaned.unicodeScalars.split(separator: "/").map(String.init)

        // Hidden files and directories are always excluded, matching FileManager `.skipsHiddenFiles`.
        if components.contains(where: { $0.unicodeScalars.first == "." }) {
            return true
        }

        for pattern in normalizedExclusions {
            let hasWildcard = Self.hasWildcard(pattern)
            if pattern.unicodeScalars.contains("/") {
                if hasWildcard {
                    if pattern.hasSuffix("/**") {
                        let prefix = String(pattern.dropLast(3))
                        if !prefix.isEmpty && components.starts(with: prefix.unicodeScalars.split(separator: "/").map(String.init)) {
                            return true
                        }
                    }
                    if fnmatch(pattern, cleaned, FNM_PATHNAME) == 0 {
                        return true
                    }
                    // Also check ancestor directory prefixes so descendants of a matched directory are excluded.
                    var prefix = ""
                    for index in 0..<(components.count - 1) {
                        prefix = prefix.isEmpty ? components[index] : "\(prefix)/\(components[index])"
                        if fnmatch(pattern, prefix, FNM_PATHNAME) == 0 {
                            return true
                        }
                    }
                } else {
                    if components.starts(with: pattern.unicodeScalars.split(separator: "/").map(String.init)) {
                        return true
                    }
                }
            } else {
                if hasWildcard {
                    if components.contains(where: { fnmatch(pattern, $0, 0) == 0 }) {
                        return true
                    }
                } else {
                    if components.contains(pattern) {
                        return true
                    }
                }
            }
        }

        return false
    }

    static func isDirectoryAvailable(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let canonical = canonicalDirectoryURL(for: url)
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDir),
              isDir.boolValue,
              FileManager.default.isReadableFile(atPath: canonical.path) else {
            return false
        }
        return true
    }

    static func relativePath(from root: URL, to target: URL) -> String? {
        let canonicalRoot = canonicalDirectoryURL(for: root)
        let standardizedTarget = target.standardizedFileURL
        let rootParts = canonicalRoot.pathComponents
        let targetParts = standardizedTarget.pathComponents
        guard targetParts.count >= rootParts.count,
              Array(targetParts.prefix(rootParts.count)) == rootParts else {
            return nil
        }
        return targetParts.dropFirst(rootParts.count).joined(separator: "/")
    }

    static func detectOverlap(
        candidateURL: URL,
        existingLibraries: [LibraryRecord],
        ignoringLibraryID: UUID? = nil
    ) -> LibraryOverlap? {
        let candidateCanonical = canonicalDirectoryURL(for: candidateURL)
        let candidateIdentity = filesystemIdentity(of: candidateCanonical)

        for existing in existingLibraries where existing.id != ignoringLibraryID {
            let existingCanonical = canonicalDirectoryURL(for: existing.rootURL)
            if let candidateIdentity,
               let existingIdentity = filesystemIdentity(of: existingCanonical),
               candidateIdentity == existingIdentity {
                return .exactDuplicate(existing: existing)
            }
            if candidateCanonical.path == existingCanonical.path {
                return .exactDuplicate(existing: existing)
            }
            if pathComponentsContain(root: existingCanonical, candidate: candidateCanonical),
               let sub = relativePath(from: existingCanonical, to: candidateCanonical),
               !sub.isEmpty {
                return .insideExisting(existing: existing, relativeSubpath: sub)
            }
            if pathComponentsContain(root: candidateCanonical, candidate: existingCanonical) {
                return .enclosesExisting(existing: existing)
            }
        }
        return nil
    }

    /// Resolves a local asset (e.g., image) relative to `documentURL` strictly inside `libraryRoot`.
    static func resolveLocalAssetURL(
        source: String,
        relativeTo documentURL: URL,
        in libraryRoot: URL
    ) -> URL? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") || trimmed.hasPrefix("data:") || trimmed.hasPrefix("javascript:") {
            return nil
        }
        let pathOnly = MarkdownAttachment.decodedPath(trimmed)
        guard !pathOnly.isEmpty, !pathOnly.utf8.contains(0) else { return nil }

        let canonicalRoot = canonicalDirectoryURL(for: libraryRoot)
        let baseDir = canonicalDirectoryURL(for: documentURL.deletingLastPathComponent())
        let candidate: URL
        if pathOnly.unicodeScalars.first == "/" {
            // Treat root-relative path inside markdown as relative to library root, never host filesystem root.
            let stripped = String(pathOnly.unicodeScalars.dropFirst())
            candidate = canonicalRoot.appendingPathComponent(stripped).standardizedFileURL
        } else {
            candidate = baseDir.appendingPathComponent(pathOnly).standardizedFileURL
        }

        guard pathComponentsContain(root: canonicalRoot, candidate: candidate) else { return nil }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard pathComponentsContain(root: canonicalRoot, candidate: resolved) else { return nil }
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else {
            return nil
        }
        return resolved
    }

    /// A leading slash means the library root, never the Mac's filesystem root.
    /// Callers still have to check that the result stays inside the library.
    internal static func linkCandidate(for decodedPath: String, root: URL, base: URL) -> URL {
        if decodedPath.unicodeScalars.first == "/" {
            return root.appendingPathComponent(String(decodedPath.unicodeScalars.dropFirst())).standardizedFileURL
        }
        return base.appendingPathComponent(decodedPath).standardizedFileURL
    }

    static func resolveLink(
        href: String,
        from document: DocumentID,
        in library: LibraryRecord
    ) -> ResolvedLink {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .blocked(reason: "Empty link target.")
        }

        if trimmed.hasPrefix("#") {
            let fragment = String(trimmed.dropFirst()).removingPercentEncoding ?? String(trimmed.dropFirst())
            return .internalAnchor(fragment: fragment)
        }

        let strippedControl = String(trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        if let url = URL(string: strippedControl), let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
            if ["http", "https", "mailto"].contains(scheme) {
                return .external(url)
            }
            return .blocked(reason: "Blocked unsupported link scheme: \(scheme)")
        }

        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        let pathWithoutQuery = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawPath
        let fragment = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : nil
        let decodedPath = pathWithoutQuery.removingPercentEncoding ?? pathWithoutQuery
        guard !decodedPath.isEmpty else {
            return .blocked(reason: "Empty link target.")
        }

        let canonicalRoot = canonicalDirectoryURL(for: library.rootURL)
        guard let currentURL = resolveDocumentURL(relativePath: document.relativePath, in: canonicalRoot) else {
            return .blocked(reason: "Current document could not be resolved.")
        }

        let baseDir = canonicalDirectoryURL(for: currentURL.deletingLastPathComponent())
        let candidate = linkCandidate(for: decodedPath, root: canonicalRoot, base: baseDir)

        guard pathComponentsContain(root: canonicalRoot, candidate: candidate) else {
            return .blocked(reason: "Link points outside the library “\(library.displayName)”.")
        }

        var targets: [DocumentID] = []
        let candidatesToTry = markdownLinkCandidates(for: candidate)

        for option in candidatesToTry {
            let resolved = option.resolvingSymlinksInPath().standardizedFileURL
            guard pathComponentsContain(root: canonicalRoot, candidate: resolved) else {
                return .blocked(reason: "Link target escapes library via symlink.")
            }
            guard DocumentFormat.from(fileExtension: resolved.pathExtension) != nil,
                  let path = relativePath(from: canonicalRoot, to: resolved), !path.isEmpty else { continue }
            let regular = try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile
            // A legacy placeholder has no logical directory entry for Foundation to canonicalize.
            guard let target = regular == true ? path : ICloudDrive.current.canonicalRelativePath(in: library, relativePath: path)
            else { continue }
            let id = DocumentID(libraryID: library.id, relativePath: target)
            if !targets.contains(id) { targets.append(id) }
        }

        guard let first = targets.first else { return .missing(path: decodedPath) }
        if targets.count > 1 { return .ambiguous(targets, fragment: fragment) }
        return .libraryDocument(first, fragment: fragment)
    }

    internal static func isTransientNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == CocoaError.fileReadNoSuchFile.rawValue || nsError.code == CocoaError.fileNoSuchFile.rawValue) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTransientNotFoundError(underlying)
        }
        return false
    }

    typealias ScanPreview = (_ url: URL, _ path: String, _ values: URLResourceValues, _ excluded: Bool) -> Bool

    static func scanLibrary(
        _ library: LibraryRecord, preview: ScanPreview? = nil
    ) -> Result<[DocumentItem], LibraryScanError> {
        var folders = Set<String>()
        return scanLibrary(library, folders: &folders, preview: preview)
    }

    /// Preview clients return false to prune unavailable entries before descending.
    /// Inspect hidden names only to recognize OS-confirmed legacy iCloud placeholders.
    static func scanLibrary(
        _ library: LibraryRecord, folders: inout Set<String>, preview: ScanPreview? = nil
    ) -> Result<[DocumentItem], LibraryScanError> {
        var unlisted = Set<String>()
        return scanLibrary(library, folders: &folders, unlisted: &unlisted, preview: preview)
    }

    internal static func scanLibrary(
        _ library: LibraryRecord, folders: inout Set<String>, unlisted: inout Set<String>, preview: ScanPreview? = nil
    ) -> Result<[DocumentItem], LibraryScanError> {
        (try? ICloudDrive.withoutMaterializing {
            discover(library, folders: &folders, unlisted: &unlisted, preview: preview)
        }) ?? .failure(.unreadable(library.rootPath))
    }

    private static func discover(
        _ library: LibraryRecord, folders: inout Set<String>, unlisted: inout Set<String>, preview: ScanPreview?
    ) -> Result<[DocumentItem], LibraryScanError> {
        let canonicalRoot = canonicalDirectoryURL(for: library.rootURL)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir) else {
            return .failure(.folderUnavailable(library.rootPath))
        }
        guard isDir.boolValue else {
            return .failure(.notADirectory(library.rootPath))
        }
        guard FileManager.default.isReadableFile(atPath: canonicalRoot.path) else {
            return .failure(.unreadable(library.rootPath))
        }

        if preview == nil {
            let rootStatus = ICloudDrive.current.metadata(at: canonicalRoot)
            if rootStatus.needsDownload || rootStatus.availability == .unavailable {
                unlisted.insert("")
                return .success([])
            }
        }

        let normalized = normalizedExclusions(library.exclusions)
        var resourceKeys: [URLResourceKey] = [
            .isDirectoryKey,
            .isPackageKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]

        resourceKeys.append(.isHiddenKey)
        var enumerationError: LibraryScanError?
        var deferredFolders = Set<String>()
        defer { unlisted.formUnion(deferredFolders) }

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsPackageDescendants],
            errorHandler: { failingURL, error in
                if Task.isCancelled {
                    enumerationError = .cancelled
                    return false
                }
                if isTransientNotFoundError(error) {
                    return true
                }
                let candidateRel = relativePath(from: canonicalRoot, to: failingURL.standardizedFileURL)
                    ?? relativePath(from: canonicalRoot, to: canonicalDirectoryURL(for: failingURL))
                if let candidateRel,
                   !candidateRel.isEmpty,
                   isPathExcluded(relativePath: candidateRel, normalizedExclusions: normalized, isDirectory: true) {
                    return true
                }
                if let candidateRel, preview == nil {
                    let status = ICloudDrive.current.metadata(at: failingURL)
                    if status.needsDownload || status.availability == .unavailable {
                        deferredFolders.insert(candidateRel)
                        return true
                    }
                }
                enumerationError = .unreadable(failingURL.path)
                return false
            }
        ) else {
            return .failure(.unreadable(library.rootPath))
        }

        let rootComponentsCount = canonicalRoot.pathComponents.count
        var items: [DocumentItem] = []

        for case let fileURL as URL in enumerator {
            if Task.isCancelled {
                return .failure(.cancelled)
            }
            if let enumerationError {
                return .failure(enumerationError)
            }

            let standardized = fileURL.standardizedFileURL
            var relPath = standardized.pathComponents.dropFirst(rootComponentsCount).joined(separator: "/")

            let values: URLResourceValues
            do {
                values = try fileURL.resourceValues(forKeys: Set(resourceKeys))
            } catch {
                if isTransientNotFoundError(error) {
                    continue
                }
                if !relPath.isEmpty,
                   isPathExcluded(relativePath: relPath, normalizedExclusions: normalized, isDirectory: false) {
                    continue
                }
                return .failure(.unreadable(fileURL.path))
            }

            if values.isSymbolicLink == true {
                continue
            }
            guard !relPath.isEmpty else { continue }

            var name = fileURL.lastPathComponent
            let placeholder = values.isRegularFile == true ? ICloudDrive.logicalName(forPlaceholder: name) : nil
            if let placeholder {
                name = placeholder
                relPath = ((relPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
                guard !isPathExcluded(relativePath: relPath, normalizedExclusions: normalized),
                      ICloudDrive.current.metadata(at: fileURL).checkingDataless(true).needsDownload else { continue }
                // A physical sibling (including a hidden file or symlink) takes precedence.
                var sibling = stat()
                guard lstat(canonicalRoot.appendingPathComponent(relPath, isDirectory: false).path, &sibling) != 0,
                      errno == ENOENT else { continue }
            }
            let excluded = (placeholder == nil && values.isHidden == true) || isPathExcluded(
                relativePath: relPath, normalizedExclusions: normalized, isDirectory: values.isDirectory == true
            )
            if preview?(fileURL, relPath, values, excluded) == false || excluded {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isDirectory == true {
                if values.isPackage != true {
                    folders.insert(relPath)
                    let metadata = ICloudDrive.current.metadata(at: fileURL)
                    if metadata.needsDownload || metadata.availability == .unavailable {
                        unlisted.insert(relPath)
                        enumerator.skipDescendants()
                    }
                }
                continue
            }
            guard values.isRegularFile == true,
                  let format = DocumentFormat.from(fileExtension: (name as NSString).pathExtension) else { continue }
            let cloudOnly = placeholder != nil || ICloudDrive.current.metadata(at: fileURL).needsDownload

            let docID = DocumentID(libraryID: library.id, relativePath: relPath)
            let stem = (name as NSString).deletingPathExtension
            let dirPath = docID.directoryPath

            items.append(
                DocumentItem(
                    id: docID,
                    title: stem.isEmpty ? name : stem,
                    fileName: name,
                    relativePath: relPath,
                    directoryPath: dirPath,
                    format: format,
                    fileSize: Int64(values.fileSize ?? 0),
                    modifiedAt: values.contentModificationDate,
                    isCloudOnly: cloudOnly
                )
            )
        }

        if Task.isCancelled {
            return .failure(.cancelled)
        }
        if let enumerationError {
            return .failure(enumerationError)
        }

        items.sort {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
        return .success(items)
    }

    static func buildFolderTree(for libraryID: UUID, from items: [DocumentItem], folders: Set<String> = []) -> [FolderNode] {
        final class BuilderNode {
            let name: String
            let relativePath: String
            var children: [String: BuilderNode] = [:]
            var directCount: Int = 0

            init(name: String, relativePath: String) {
                self.name = name
                self.relativePath = relativePath
            }

            func freeze(libraryID: UUID) -> FolderNode {
                let sortedChildren = children.values
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    .map { $0.freeze(libraryID: libraryID) }
                let totalCount = directCount + sortedChildren.reduce(0) { $0 + $1.documentCount }
                return FolderNode(
                    libraryID: libraryID,
                    name: name,
                    relativePath: relativePath,
                    children: sortedChildren,
                    documentCount: totalCount
                )
            }
        }

        let root = BuilderNode(name: "", relativePath: "")
        func directory(_ dir: String) -> BuilderNode {
            guard !dir.isEmpty else { return root }
            let components = dir.unicodeScalars.split(separator: "/").map(String.init)
            var current = root
            var accumulated = ""
            for comp in components {
                accumulated = accumulated.isEmpty ? comp : "\(accumulated)/\(comp)"
                if let existing = current.children[comp] {
                    current = existing
                } else {
                    let next = BuilderNode(name: comp, relativePath: accumulated)
                    current.children[comp] = next
                    current = next
                }
            }
            return current
        }
        for path in folders { _ = directory(path) }
        for item in items { directory(item.directoryPath).directCount += 1 }

        return root.children.values
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { $0.freeze(libraryID: libraryID) }
    }
}
