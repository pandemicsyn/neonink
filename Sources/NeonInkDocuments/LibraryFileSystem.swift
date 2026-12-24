import Foundation

public enum LibraryFileSystem {
    public static func canonicalDirectoryURL(for url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Resolves a `DocumentID` within its owning `LibraryRecord`.
    public static func resolveDocumentURL(for documentID: DocumentID, in library: LibraryRecord) -> URL? {
        guard documentID.libraryID == library.id else { return nil }
        return resolveDocumentURL(relativePath: documentID.relativePath, in: library.rootURL)
    }

    public static func markdownLinkCandidates(for candidate: URL) -> [URL] {
        guard candidate.pathExtension.isEmpty else { return [candidate] }
        return [
            candidate,
            candidate.appendingPathExtension("md"),
            candidate.appendingPathExtension("markdown")
        ]
    }

    /// Checks whether `candidate` is equal to or strictly inside `root` by path components.
    public static func pathComponentsContain(root: URL, candidate: URL) -> Bool {
        let rootParts = canonicalDirectoryURL(for: root).pathComponents
        let candidateParts = candidate.standardizedFileURL.pathComponents
        guard candidateParts.count >= rootParts.count else { return false }
        return Array(candidateParts.prefix(rootParts.count)) == rootParts
    }

    /// Strictly resolves a document relative path within `libraryRoot`.
    /// Rejects path traversal (`..`), symlinks pointing outside `libraryRoot`, and non-regular files.
    public static func resolveDocumentURL(relativePath: String, in libraryRoot: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let canonicalRoot = canonicalDirectoryURL(for: libraryRoot)
        let candidate = canonicalRoot.appendingPathComponent(relativePath).standardizedFileURL
        guard pathComponentsContain(root: canonicalRoot, candidate: candidate) else { return nil }

        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard pathComponentsContain(root: canonicalRoot, candidate: resolved) else { return nil }

        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true else {
            return nil
        }
        return resolved
    }
}
