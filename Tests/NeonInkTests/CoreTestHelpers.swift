import Foundation
@testable import NeonInkCore
import XCTest

enum TestHelperError: Error, LocalizedError {
    case directoryEnumerationFailed(String)

    var errorDescription: String? {
        switch self {
        case .directoryEnumerationFailed(let path):
            "Failed to enumerate directory at \(path)"
        }
    }
}

struct DirectoryEntrySnapshot: Equatable {
    let isDirectory: Bool
    let size: Int64
    let sha256Hex: String?
}

func makeTempDirectory(prefix: String = "NeonInkTests") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

extension XCTestCase {
    func makeAutoCleaningTempDirectory(prefix: String = "NeonInkTests") throws -> URL {
        let dir = try makeTempDirectory(prefix: prefix)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }
}

func assertThrowsError(
    _ expected: AnnotationStoreError,
    _ message: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        XCTFail(message ?? "Expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? AnnotationStoreError, expected, file: file, line: line)
    }
}

@discardableResult
func writeBytes(
    _ data: Data,
    to relativePath: String,
    in root: URL,
    atomic: Bool = true
) throws -> URL {
    let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
    try FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    if atomic {
        try data.write(to: fileURL, options: .atomic)
    } else {
        try data.write(to: fileURL)
    }
    return fileURL
}

@discardableResult
func writeUTF8(
    _ content: String,
    to relativePath: String,
    in root: URL,
    atomic: Bool = true
) throws -> URL {
    try writeBytes(Data(content.utf8), to: relativePath, in: root, atomic: atomic)
}

func writeAtomic(_ data: Data, to url: URL) throws {
    try writeBytes(data, to: url.lastPathComponent, in: url.deletingLastPathComponent())
}

func sha256(_ text: String) -> String {
    DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
}

func directorySnapshot(at root: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: []
    )
    let standardizedRoot = root.standardizedFileURL.path
    let prefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : standardizedRoot + "/"
    while let url = enumerator?.nextObject() as? URL {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        if values.isRegularFile == true {
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
            result[relative] = try Data(contentsOf: url)
        }
    }
    return result
}

func snapshotDirectoryInventory(at root: URL) throws -> [String: DirectoryEntrySnapshot] {
    let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: root)
    var inventory: [String: DirectoryEntrySnapshot] = [:]

    // Relative names stay consistent even when a broken link cannot resolve /var to /private/var.
    guard let enumerator = FileManager.default.enumerator(atPath: canonicalRoot.path) else {
        throw TestHelperError.directoryEnumerationFailed(canonicalRoot.path)
    }

    for case let relPath as String in enumerator {
        let url = canonicalRoot.appendingPathComponent(relPath)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])

        if values.isSymbolicLink == true {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            let digest = DocumentRevisionHasher.sha256Hex(data: Data(destination.utf8))
            inventory[relPath] = DirectoryEntrySnapshot(
                isDirectory: false,
                size: Int64(destination.utf8.count),
                sha256Hex: "symlink:\(digest)"
            )
            enumerator.skipDescendants()
            continue
        }

        if values.isDirectory == true {
            inventory[relPath] = DirectoryEntrySnapshot(isDirectory: true, size: 0, sha256Hex: nil)
        } else {
            let data = try Data(contentsOf: url)
            let digest = DocumentRevisionHasher.sha256Hex(data: data)
            inventory[relPath] = DirectoryEntrySnapshot(
                isDirectory: false,
                size: Int64(data.count),
                sha256Hex: digest
            )
        }
    }

    return inventory
}

/// The filters of a WebKit content rule list, in order, with the action each one triggers.
func contentRules(in json: String) throws -> [(filter: String, action: String)] {
    struct Rule: Decodable {
        struct Trigger: Decodable {
            let filter: String
            enum CodingKeys: String, CodingKey { case filter = "url-filter" }
        }

        struct Action: Decodable { let type: String }
        let trigger: Trigger
        let action: Action
    }
    return try JSONDecoder().decode([Rule].self, from: Data(json.utf8)).map { ($0.trigger.filter, $0.action.type) }
}

/// True when an exception in the rule list reaches this address.
func rulesAllow(_ address: String, in rules: [(filter: String, action: String)]) -> Bool {
    rules.contains {
        $0.action == "ignore-previous-rules" && address.range(of: $0.filter, options: .regularExpression) != nil
    }
}

func allEntries(in root: URL) throws -> [String] {
    let canonical = LibraryFileSystem.canonicalDirectoryURL(for: root)
    return try FileManager.default.subpathsOfDirectory(atPath: canonical.path).sorted()
}

func makeWorkspace(prefix: String = "AnnotationTests") throws -> (workspace: URL, stateURL: URL) {
    let workspace = try makeTempDirectory(prefix: prefix)
    let stateURL = workspace
        .appendingPathComponent("AppSupport", isDirectory: true)
        .appendingPathComponent("state.json", isDirectory: false)
    return (workspace, stateURL)
}

func captureAnchor(
    in text: String,
    substring: String,
    surface: AnchorSurfaceKind = .renderedMarkdown,
    revision: String = "rev-1",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> TextQuoteAnchor {
    let nsRange = (text as NSString).range(of: substring)
    XCTAssertNotEqual(nsRange.location, NSNotFound, "Expected substring in sample text", file: file, line: line)
    return try XCTUnwrap(
        TextQuoteAnchor.capture(
            in: text,
            range: nsRange,
            surface: surface,
            revision: revision
        ),
        file: file,
        line: line
    )
}

func markAsPackageDirectory(_ url: URL, isPackage: Bool = true) throws {
    var mutableURL = url
    var values = URLResourceValues()
    values.isPackage = isPackage
    try mutableURL.setResourceValues(values)
}

func isCaseSensitiveVolume(for library: LibraryRecord) throws -> Bool {
    let pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library)
    defer { pinnedRoot.close() }
    return pinnedRoot.isCaseSensitiveVolume
}

/// Reading state with one folded section, for checks that private state stays in the app.
func sampleDocumentFolds(path: String) -> DocumentFolds {
    var folds = DocumentFolds()
    folds[path] = [MarkdownFoldID(Data(repeating: 1, count: 32))]
    return folds
}

func saveLibraries(_ libraries: [LibraryRecord], to stateURL: URL) throws {
    let persistence = PersistenceStore(fileURL: stateURL)
    try persistence.save(AppStateSnapshot(libraries: libraries))
}

func asciiSTL(scale: Float = 1) -> Data {
    Data("""
    solid part
      facet normal 0 0 1
        outer loop
          vertex 0 0 0
          vertex \(scale) 0 0
          vertex 0 \(scale) 0
        endloop
      endfacet
    endsolid part
    """.utf8)
}

func makeLibrary(
    at dir: URL,
    exclusions: [String] = LibraryRecord.defaultExclusions
) throws -> LibraryRecord {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return LibraryRecord(
        displayName: "CAD",
        rootPath: dir.path,
        exclusions: exclusions,
        rootIdentity: LibraryRootIdentity.capture(at: dir)
    )
}

/// One sender and one waiter. A signal sent before registration stays buffered.
/// Timeout and task cancellation both end the stream without leaving a suspended waiter.
struct OneShotTestSignal: Sendable {
    private let channel = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func signal() {
        channel.continuation.yield(())
        channel.continuation.finish()
    }

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            channel.continuation.finish()
        }
        defer { timer.cancel() }
        var iterator = channel.stream.makeAsyncIterator()
        return await iterator.next() != nil && !Task.isCancelled
    }
}
