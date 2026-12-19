import Darwin
import Foundation
import NeonInkCore
import XCTest

final class MCPReadSecurityTests: XCTestCase {
    private func makeTempDirectory(prefix: String = "MCPReadSecurity") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeBytes(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        try writeBytes(Data(text.utf8), to: relativePath, in: root)
    }

    private func assertNoHostPathLeak(_ error: Error, forbiddenSubstrings: [String]) {
        let description = error.localizedDescription
        for forbidden in forbiddenSubstrings where !forbidden.isEmpty {
            XCTAssertFalse(
                description.contains(forbidden),
                "Error leaked forbidden path '\(forbidden)': \(description)"
            )
        }
    }

    // MARK: - Path Traversal & Absolute Paths

    func testRejectsPathTraversalAbsolutePathsAndInvalidSegments() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("SharedLib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try writeUTF8("# Outside Secret\n", to: "outside.md", in: workspace)
        try writeUTF8("# Inside\n", to: "docs/note.md", in: libRoot)

        let library = LibraryRecord(displayName: "Shared", rootPath: libRoot.path)
        let badPaths = [
            "",
            "../outside.md",
            "docs/../../outside.md",
            "./docs/note.md",
            "docs/./note.md",
            "docs//note.md",
            "docs/note.md/",
            "/etc/passwd",
            libRoot.appendingPathComponent("docs/note.md").path,
            "docs/note\0.md"
        ]

        for badPath in badPaths {
            XCTAssertThrowsError(try MCPReadService.read(library: library, path: badPath)) { error in
                guard case MCPReadError.invalidPath = error else {
                    return XCTFail("Expected invalidPath for '\(badPath)', got \(error)")
                }
                assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, libRoot.path])
            }

            XCTAssertThrowsError(try MCPReadService.outline(library: library, path: badPath)) { error in
                guard case MCPReadError.invalidPath = error else {
                    return XCTFail("Expected invalidPath in outline for '\(badPath)', got \(error)")
                }
            }

            XCTAssertThrowsError(try MCPReadService.backlinks(library: library, path: badPath)) { error in
                guard case MCPReadError.invalidPath = error else {
                    return XCTFail("Expected invalidPath in backlinks for '\(badPath)', got \(error)")
                }
            }
        }

        // Invalid pathPrefix in discovery and search must also fail cleanly
        for badPrefix in ["../outside", "/abs/path", "docs/../other", "docs//sub", "./docs"] {
            XCTAssertThrowsError(
                try MCPReadService.listDocuments(in: [library], pathPrefix: badPrefix)
            ) { error in
                guard case MCPReadError.invalidPath = error else {
                    return XCTFail("Expected invalidPath for pathPrefix '\(badPrefix)', got \(error)")
                }
            }

            XCTAssertThrowsError(
                try MCPReadService.search(query: "Inside", in: [library], pathPrefix: badPrefix)
            ) { error in
                guard case MCPReadError.invalidPath = error else {
                    return XCTFail("Expected invalidPath for search pathPrefix '\(badPrefix)', got \(error)")
                }
            }
        }
    }

    // MARK: - Symlinks (Escaping, Internal, Directory, Broken)

    func testRejectsAndSkipsAllSymlinkForms() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let privateRoot = workspace.appendingPathComponent("Private", isDirectory: true)
        let sharedRoot = workspace.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedRoot, withIntermediateDirectories: true)

        let privateSecret = try writeUTF8("# Private Secret\nNeedleExternal\n", to: "secret.md", in: privateRoot)
        let normalDoc = try writeUTF8("# Normal\nNeedleNormal\n", to: "normal.md", in: sharedRoot)

        // 1. Escaping leaf file symlink
        let escapeLeaf = sharedRoot.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: escapeLeaf, withDestinationURL: privateSecret)

        // 2. Internal leaf file symlink
        let internalLeaf = sharedRoot.appendingPathComponent("alias.md")
        try FileManager.default.createSymbolicLink(at: internalLeaf, withDestinationURL: normalDoc)

        // 3. Escaping intermediate directory symlink
        let escapeDir = sharedRoot.appendingPathComponent("linked-private")
        try FileManager.default.createSymbolicLink(at: escapeDir, withDestinationURL: privateRoot)

        // 4. Internal intermediate directory symlink
        let realSubdir = sharedRoot.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realSubdir, withIntermediateDirectories: true)
        try writeUTF8("# Nested\nNeedleNested\n", to: "real-dir/inside.md", in: sharedRoot)
        let internalDirLink = sharedRoot.appendingPathComponent("alias-dir")
        try FileManager.default.createSymbolicLink(at: internalDirLink, withDestinationURL: realSubdir)

        // 5. Broken symlink
        let brokenLink = sharedRoot.appendingPathComponent("broken.md")
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: workspace.appendingPathComponent("does-not-exist.md")
        )

        let library = LibraryRecord(displayName: "Shared", rootPath: sharedRoot.path)

        let symlinkPaths = [
            "escape.md",
            "alias.md",
            "linked-private/secret.md",
            "alias-dir/inside.md",
            "broken.md"
        ]

        for path in symlinkPaths {
            XCTAssertThrowsError(try MCPReadService.read(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .symlinkNotAllowed(path: path))
                assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, privateRoot.path, sharedRoot.path])
            }
            XCTAssertThrowsError(try MCPReadService.outline(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .symlinkNotAllowed(path: path))
            }
            XCTAssertThrowsError(try MCPReadService.backlinks(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .symlinkNotAllowed(path: path))
            }
        }

        // Discovery must only return real non-symlink regular documents
        let listed = try MCPReadService.listDocuments(in: library)
        XCTAssertEqual(listed.documents.map(\.path), ["normal.md", "real-dir/inside.md"])

        // Search must never find content reachable only through symlinks
        let externalHits = try MCPReadService.search(query: "NeedleExternal", in: [library])
        XCTAssertTrue(externalHits.hits.isEmpty)

        // Search must only return the canonical non-symlink file, not aliased duplicates
        let normalHits = try MCPReadService.search(query: "NeedleNormal", in: [library])
        XCTAssertEqual(normalHits.hits.map(\.path), ["normal.md"])

        let nestedHits = try MCPReadService.search(query: "NeedleNested", in: [library])
        XCTAssertEqual(nestedHits.hits.map(\.path), ["real-dir/inside.md"])
    }

    // MARK: - Non-Regular Files (Directories & FIFOs)

    func testRejectsNonRegularFilesWithoutBlocking() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeUTF8("# Valid\n", to: "valid.md", in: root)

        // Directory with .md extension
        let dirNamedMD = root.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: dirNamedMD, withIntermediateDirectories: true)

        // FIFO named pipe with .md extension
        let fifoPath = root.appendingPathComponent("pipe.md").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o600), 0)

        let library = LibraryRecord(displayName: "Lib", rootPath: root.path)

        XCTAssertThrowsError(try MCPReadService.read(library: library, path: "folder.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .notRegularFile(path: "folder.md"))
        }

        XCTAssertThrowsError(try MCPReadService.read(library: library, path: "pipe.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .notRegularFile(path: "pipe.md"))
        }

        // Discovery and search must skip both without blocking
        let listed = try MCPReadService.listDocuments(in: library)
        XCTAssertEqual(listed.documents.map(\.path), ["valid.md"])

        let search = try MCPReadService.search(query: "Valid", in: [library])
        XCTAssertEqual(search.hits.map(\.path), ["valid.md"])
    }

    // MARK: - Exclusions, Hidden Files & Unsupported File Types

    func testEnforcesExclusionsHiddenFilesAndSupportedExtensionsConsistently() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try writeUTF8("# Visible MD\nSharedToken\n", to: "visible.md", in: root)
        try writeUTF8("<html><title>Report</title><body><p>SharedToken</p></body></html>", to: "report.html", in: root)
        try writeUTF8("# Uppercase\nSharedToken\n", to: "UPPER.MD", in: root)
        try writeUTF8("# Hidden File\nSharedToken\n", to: ".hidden.md", in: root)
        try writeUTF8("# Hidden Dir\nSharedToken\n", to: ".git/commit.md", in: root)
        try writeUTF8("# Default Excluded\nSharedToken\n", to: "node_modules/pkg/README.md", in: root)
        try writeUTF8("# Custom Prefix\nSharedToken\n", to: "private/notes/plan.md", in: root)
        try writeUTF8("# Custom Glob\nSharedToken\n", to: "draft.tmp.md", in: root)
        try writeUTF8("# Case Exclusion\nSharedToken\n", to: "SecretDir/plan.md", in: root)
        try writeUTF8("SharedToken plain text", to: "plain.txt", in: root)
        try writeUTF8("{\"key\":\"SharedToken\"}", to: "data.json", in: root)

        let library = LibraryRecord(
            displayName: "Lib",
            rootPath: root.path,
            exclusions: LibraryRecord.defaultExclusions + ["private/notes", "*.tmp.md", "SecretDir"]
        )

        let excludedPaths = [
            ".hidden.md",
            ".git/commit.md",
            "node_modules/pkg/README.md",
            "private/notes/plan.md",
            "draft.tmp.md",
            "SecretDir/plan.md"
        ]
        for path in excludedPaths {
            XCTAssertThrowsError(try MCPReadService.read(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path))
            }
        }

        // On case-insensitive macOS APFS, requesting `secretdir/plan.md` must still be blocked
        // via F_GETPATH real-case verification (or notFound on case-sensitive volumes).
        XCTAssertThrowsError(try MCPReadService.read(library: library, path: "secretdir/plan.md")) { error in
            guard let readError = error as? MCPReadError else {
                return XCTFail("Unexpected error type: \(error)")
            }
            XCTAssertTrue(
                readError == .excludedPath(path: "secretdir/plan.md")
                    || readError == .documentNotFound(path: "secretdir/plan.md"),
                "Unexpected error: \(readError)"
            )
        }

        // Unsupported extensions rejected
        for path in ["plain.txt", "data.json", "noextension"] {
            XCTAssertThrowsError(try MCPReadService.read(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .unsupportedFileType(path: path))
            }
        }

        // Discovery & search only see the 3 valid non-excluded MD/HTML files
        let listed = try MCPReadService.listDocuments(in: library)
        XCTAssertEqual(listed.documents.map(\.path), ["UPPER.MD", "report.html", "visible.md"])

        let searched = try MCPReadService.search(query: "SharedToken", in: [library])
        XCTAssertEqual(Set(searched.hits.map(\.path)), Set(["UPPER.MD", "report.html", "visible.md"]))
    }

    // MARK: - Private Library Isolation, Unavailable Root, UTF-8, & Size Cap

    func testPrivateLibraryIsolationAndNoPrivateRootMetadataInErrors() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let sharedRoot = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let privateRoot = workspace.appendingPathComponent("TopSecretPersonalNotes", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true)

        try writeUTF8("# Public\nCommonPhrase\n", to: "public.md", in: sharedRoot)
        try writeUTF8("# Private\nPrivateOnlyPhrase CommonPhrase\n", to: "diary.md", in: privateRoot)

        let sharedLib = LibraryRecord(displayName: "Shared", rootPath: sharedRoot.path)
        let privateLib = LibraryRecord(displayName: "Private", rootPath: privateRoot.path)

        // Only pass pre-authorized `sharedLib`
        let searchAll = try MCPReadService.search(query: "CommonPhrase", in: [sharedLib])
        XCTAssertEqual(searchAll.hits.map(\.libraryID), [sharedLib.id])

        let searchPrivatePhrase = try MCPReadService.search(query: "PrivateOnlyPhrase", in: [sharedLib])
        XCTAssertTrue(searchPrivatePhrase.hits.isEmpty)

        // Explicitly targeting an unauthorized libraryID must throw without leaking rootPath
        XCTAssertThrowsError(
            try MCPReadService.search(query: "CommonPhrase", in: [sharedLib], libraryID: privateLib.id)
        ) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: privateLib.id))
            assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, privateRoot.path, "TopSecretPersonalNotes"])
        }

        // Unavailable library root on disk throws without leaking its path
        let missingRoot = workspace.appendingPathComponent("MissingPrivateRoot", isDirectory: true)
        let missingLib = LibraryRecord(displayName: "Missing", rootPath: missingRoot.path)
        XCTAssertThrowsError(try MCPReadService.read(library: missingLib, path: "a.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: missingLib.id))
            assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, missingRoot.path, "MissingPrivateRoot"])
        }
    }

    func testInvalidUTF8AndMaxBytesHandling() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let invalidBytes = Data([0xFF, 0xFE, 0x00, 0x80])
        try writeBytes(invalidBytes, to: "broken.md", in: root)
        try writeUTF8(String(repeating: "a", count: 512), to: "sized.md", in: root)

        let library = LibraryRecord(displayName: "Lib", rootPath: root.path)

        // Raw read returns exact bytes even for non-UTF-8
        let rawBytes = try MCPReadService.read(library: library, path: "broken.md")
        XCTAssertEqual(rawBytes, invalidBytes)

        // UTF-8 document read & outline reject invalid UTF-8
        XCTAssertThrowsError(try MCPReadService.readDocument(library: library, path: "broken.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .invalidUTF8(path: "broken.md"))
        }
        XCTAssertThrowsError(try MCPReadService.outline(library: library, path: "broken.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .invalidUTF8(path: "broken.md"))
        }

        // Oversized read rejected cleanly
        XCTAssertThrowsError(try MCPReadService.readDocument(library: library, path: "sized.md", maxBytes: 128)) { error in
            XCTAssertEqual(
                error as? MCPReadError,
                .fileTooLarge(path: "sized.md", actualBytes: 512, maxBytes: 128)
            )
        }
    }
}
