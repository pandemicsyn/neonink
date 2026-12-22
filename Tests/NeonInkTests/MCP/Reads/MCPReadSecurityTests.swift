import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class MCPReadSecurityTests: XCTestCase {
    func testBacklinksKeepRootRelativeAndNestedUnicodePathsDistinct() throws {
        let root = try makeTempDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path,
                                    rootIdentity: LibraryRootIdentity.capture(at: root))
        let note = "\u{0301}Plan.md"
        let source = "Trips/\u{0301}Route.md"
        try writeUTF8("Root", to: note, in: root)
        try writeUTF8("Nested", to: "Trips/" + note, in: root)
        try writeUTF8("[Plan](/%CC%81Plan.md)", to: source, in: root)
        XCTAssertEqual(try MCPReadService.backlinks(library: library, path: note).backlinks.map(\.path), [source])
        XCTAssertTrue(try MCPReadService.backlinks(library: library, path: "Trips/" + note).backlinks.isEmpty)
    }

    func testFolderFilterKeepsNamesBeginningWithCombiningMarks() throws {
        let root = try makeTempDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, exclusions: ["Private"],
                                    rootIdentity: LibraryRootIdentity.capture(at: root))
        let nested = "Trips/\u{0301}Iceland"
        let first = nested + "/Aurora.md"
        let second = "Trips/\u{0301}Plan.md"
        for path in [first, second, "TripsArchive/Aurora.md", "Trips/Private/\u{0301}Day.md"] {
            try writeUTF8("Note", to: path, in: root)
        }
        let all = try MCPReadService.listDocuments(in: library, pathPrefix: "Trips")
        XCTAssertEqual(Set(all.documents.map(\.path)), [first, second])
        let subset = try MCPReadService.listDocuments(in: library, pathPrefix: nested)
        XCTAssertEqual(subset.documents.map(\.path), [first])
    }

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

    // MARK: - Root Swap After Authorization & Legitimate /var and /tmp Aliases

    func testLegitimateMacOSVarAndTmpAliasesWorkWhileSwappedLeafOrAncestorFailsClosed() throws {
        // 1. Verify legitimate /tmp alias and /private/tmp canonical path both work
        let tmpDirName = "MCPTmpAlias-\(UUID().uuidString)"
        let tmpAliasURL = URL(fileURLWithPath: "/tmp/\(tmpDirName)", isDirectory: true)
        let privateTmpURL = URL(fileURLWithPath: "/private/tmp/\(tmpDirName)", isDirectory: true)
        try FileManager.default.createDirectory(at: privateTmpURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: privateTmpURL) }

        try writeUTF8("# Tmp Doc\nTmpNeedle\n", to: "doc.md", in: privateTmpURL)

        let tmpAliasLib = LibraryRecord(displayName: "TmpAlias", rootPath: tmpAliasURL.path)
        let privateTmpLib = LibraryRecord(displayName: "PrivateTmp", rootPath: privateTmpURL.path)

        XCTAssertEqual(
            String(decoding: try MCPReadService.read(library: tmpAliasLib, path: "doc.md"), as: UTF8.self),
            "# Tmp Doc\nTmpNeedle\n"
        )
        XCTAssertEqual(try MCPReadService.listDocuments(in: tmpAliasLib).documents.map(\.path), ["doc.md"])
        XCTAssertEqual(try MCPReadService.search(query: "TmpNeedle", in: [tmpAliasLib]).hits.map(\.path), ["doc.md"])
        XCTAssertEqual(
            String(decoding: try MCPReadService.read(library: privateTmpLib, path: "doc.md"), as: UTF8.self),
            "# Tmp Doc\nTmpNeedle\n"
        )

        // 2. Verify legitimate /var/folders temp alias works, then swap LEAF root for symlink to private vault
        let workspace = try makeTempDirectory(prefix: "MCPRootSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let parentDir = workspace.appendingPathComponent("Parent", isDirectory: true)
        let sharedRoot = parentDir.appendingPathComponent("SharedLib", isDirectory: true)
        let vaultRoot = workspace.appendingPathComponent("PrivateVault", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)

        try writeUTF8("# Shared\nSharedContent\n", to: "note.md", in: sharedRoot)
        try writeUTF8("# Vault Secret\nVaultOnlySecret\n", to: "note.md", in: vaultRoot)

        // Authorize library before any swap (using /var/... alias path from temporaryDirectory)
        let authorizedLib = LibraryRecord(displayName: "Shared", rootPath: sharedRoot.path)
        XCTAssertTrue(
            String(decoding: try MCPReadService.read(library: authorizedLib, path: "note.md"), as: UTF8.self)
                .contains("SharedContent")
        )

        // Swap the authorized leaf directory with a symlink pointing to PrivateVault
        try FileManager.default.removeItem(at: sharedRoot)
        try FileManager.default.createSymbolicLink(at: sharedRoot, withDestinationURL: vaultRoot)

        XCTAssertThrowsError(try MCPReadService.read(library: authorizedLib, path: "note.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
            assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, vaultRoot.path, "PrivateVault"])
        }
        XCTAssertThrowsError(try MCPReadService.listDocuments(in: authorizedLib)) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
        }
        XCTAssertThrowsError(
            try MCPReadService.search(query: "VaultOnlySecret", in: [authorizedLib], libraryID: authorizedLib.id)
        ) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
        }
        // Multi-library search without libraryID skips the swapped root and leaks nothing
        XCTAssertTrue(try MCPReadService.search(query: "VaultOnlySecret", in: [authorizedLib]).hits.isEmpty)
        XCTAssertThrowsError(try MCPReadService.outline(library: authorizedLib, path: "note.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
        }
        XCTAssertThrowsError(try MCPReadService.backlinks(library: authorizedLib, path: "note.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
        }

        // 3. Swap an ANCESTOR directory (`Parent`) with a symlink to `AltParent` containing a real `SharedLib`
        let altParent = workspace.appendingPathComponent("AltParent", isDirectory: true)
        let altShared = altParent.appendingPathComponent("SharedLib", isDirectory: true)
        try FileManager.default.createDirectory(at: altShared, withIntermediateDirectories: true)
        try writeUTF8("# Swapped Ancestor Secret\nAncestorSecret\n", to: "note.md", in: altShared)

        try FileManager.default.removeItem(at: parentDir)
        try FileManager.default.createSymbolicLink(at: parentDir, withDestinationURL: altParent)

        XCTAssertThrowsError(try MCPReadService.read(library: authorizedLib, path: "note.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
            assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, altParent.path, "AltParent"])
        }
        XCTAssertThrowsError(try MCPReadService.listDocuments(in: authorizedLib)) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: authorizedLib.id))
        }
        XCTAssertTrue(try MCPReadService.search(query: "AncestorSecret", in: [authorizedLib]).hits.isEmpty)

        // 4. Root path containing `..` segments is rejected
        let traversalLib = LibraryRecord(
            displayName: "BadRoot",
            rootPath: workspace.path + "/AltParent/../PrivateVault"
        )
        XCTAssertThrowsError(try MCPReadService.read(library: traversalLib, path: "note.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: traversalLib.id))
        }
    }

    // MARK: - Excluded Aliases (Case-Insensitive APFS & Symlink Aliases)

    func testExcludedCaseAndSymlinkAliasesBlockedAcrossReadsDiscoverySearchAndBacklinks() throws {
        let workspace = try makeTempDirectory(prefix: "MCPExcludedAliases")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try writeUTF8("# Public\nVisibleToken\n", to: "public.md", in: root)
        let secretFile = try writeUTF8("# Secret\nExcludedAliasToken\n", to: "SecretDir/plan.md", in: root)
        try writeUTF8("<html><title>Build</title><body>ExcludedAliasToken</body></html>", to: "BUILD/report.html", in: root)

        // Symlink alias to excluded file and excluded directory
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("public-alias.md"),
            withDestinationURL: secretFile
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("public-dir-alias"),
            withDestinationURL: root.appendingPathComponent("SecretDir")
        )

        // Library uses lowercase `secretdir` and default `build` exclusions while on-disk uses `SecretDir` and `BUILD`
        let library = LibraryRecord(
            displayName: "Lib",
            rootPath: root.path,
            exclusions: LibraryRecord.defaultExclusions + ["secretdir"]
        )

        let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
        let isCaseSensitive = pinnedRoot.isCaseSensitiveVolume
        pinnedRoot.close()

        // Symlink aliases always rejected regardless of volume case sensitivity
        XCTAssertThrowsError(try MCPReadService.read(library: library, path: "public-alias.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .symlinkNotAllowed(path: "public-alias.md"))
        }
        XCTAssertThrowsError(try MCPReadService.read(library: library, path: "public-dir-alias/plan.md")) { error in
            XCTAssertEqual(error as? MCPReadError, .symlinkNotAllowed(path: "public-dir-alias/plan.md"))
        }

        // Case-aliased exclusions blocked on case-insensitive volumes (default macOS APFS)
        if !isCaseSensitive {
            for aliasPath in ["SecretDir/plan.md", "secretdir/plan.md", "SECRETDIR/PLAN.MD", "BUILD/report.html", "build/report.html"] {
                XCTAssertThrowsError(try MCPReadService.read(library: library, path: aliasPath)) { error in
                    XCTAssertEqual(error as? MCPReadError, .excludedPath(path: aliasPath))
                }
            }

            let listed = try MCPReadService.listDocuments(in: library)
            XCTAssertEqual(listed.documents.map(\.path), ["public.md"])

            let searched = try MCPReadService.search(query: "ExcludedAliasToken", in: [library])
            XCTAssertTrue(searched.hits.isEmpty)
        }
    }

    // MARK: - Fail-Closed When Descriptor Moves Beyond Root or F_GETPATH Fails

    func testReadAndHashFailClosedWhenFileDescriptorMovesBeyondRootOrFGetPathFails() throws {
        let workspace = try makeTempDirectory(prefix: "MCPFileEscape")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outside = workspace.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let moveTargetRead = try writeUTF8("# Read Me\nSecret\n", to: "docs/note.md", in: root)
        let moveTargetHash = try writeUTF8("# Hash Me\nSecret\n", to: "docs/hashme.md", in: root)
        let moveIntoExcluded = try writeUTF8("# Moving\nSecret\n", to: "docs/moving.md", in: root)
        try writeUTF8("# Stable\nOK\n", to: "docs/stable.md", in: root)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("SecretDir", isDirectory: true),
            withIntermediateDirectories: true
        )

        let library = LibraryRecord(
            displayName: "Lib",
            rootPath: root.path,
            exclusions: LibraryRecord.defaultExclusions + ["SecretDir"]
        )

        // 1. File descriptor moves outside root right after openat -> readRawUnderPinnedRoot fails closed
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let movedOutsideDest = outside.appendingPathComponent("escaped-read.md")
            let hooks = MCPFileAccess.TestHooks(
                afterOpenFile: { _ in
                    try? FileManager.default.moveItem(at: moveTargetRead, to: movedOutsideDest)
                }
            )
            XCTAssertThrowsError(
                try MCPFileAccess.readRawUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: "docs/note.md",
                    components: ["docs", "note.md"],
                    format: .markdown,
                    maxBytes: MCPReadService.defaultMaxFileBytes,
                    hooks: hooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .unreadableDocument(path: "docs/note.md"))
                assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, outside.path, root.path])
            }
        }

        // 2. File descriptor moves outside root right after openat -> hashFileUnderPinnedRoot fails closed
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let movedOutsideDest = outside.appendingPathComponent("escaped-hash.md")
            let hooks = MCPFileAccess.TestHooks(
                afterOpenFile: { _ in
                    try? FileManager.default.moveItem(at: moveTargetHash, to: movedOutsideDest)
                }
            )
            XCTAssertThrowsError(
                try MCPFileAccess.hashFileUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: "docs/hashme.md",
                    hooks: hooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .unreadableDocument(path: "docs/hashme.md"))
            }
        }

        // 3. File descriptor moves into an excluded directory right after openat -> rejected as excludedPath
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let excludedDest = root.appendingPathComponent("SecretDir/moving.md")
            let hooks = MCPFileAccess.TestHooks(
                afterOpenFile: { _ in
                    try? FileManager.default.moveItem(at: moveIntoExcluded, to: excludedDest)
                }
            )
            XCTAssertThrowsError(
                try MCPFileAccess.readRawUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: "docs/moving.md",
                    components: ["docs", "moving.md"],
                    format: .markdown,
                    maxBytes: MCPReadService.defaultMaxFileBytes,
                    hooks: hooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: "docs/moving.md"))
            }
        }

        // 4. F_GETPATH failure on opened file fd fails closed in BOTH read and hash (never skips checks)
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let rootFD = pinnedRoot.fd
            let failFilePathHooks = MCPFileAccess.TestHooks(
                realPathForFD: { fd in
                    fd == rootFD ? MCPFileAccess.realPathForFD(fd) : nil
                }
            )
            XCTAssertThrowsError(
                try MCPFileAccess.readRawUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: "docs/stable.md",
                    components: ["docs", "stable.md"],
                    format: .markdown,
                    maxBytes: MCPReadService.defaultMaxFileBytes,
                    hooks: failFilePathHooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .unreadableDocument(path: "docs/stable.md"))
            }
            XCTAssertThrowsError(
                try MCPFileAccess.hashFileUnderPinnedRoot(
                    pinnedRoot: pinnedRoot,
                    library: library,
                    path: "docs/stable.md",
                    hooks: failFilePathHooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .unreadableDocument(path: "docs/stable.md"))
            }
        }

        // 5. F_GETPATH failure on openPinnedRoot itself fails closed
        let failRootHooks = MCPFileAccess.TestHooks(realPathForFD: { _ in nil })
        XCTAssertThrowsError(try MCPFileAccess.openPinnedRoot(for: library, hooks: failRootHooks)) { error in
            XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: library.id))
        }
    }

    func testExclusionInventoryRejectsMovedRootAndInterruptedSubtreeInsteadOfReturningPartialCounts() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        for moveRoot in [true, false] {
            let root = workspace.appendingPathComponent(moveRoot ? "First" : "Second")
            let folder = root.appendingPathComponent("Reports")
            let original = moveRoot ? root : folder
            let moved = workspace.appendingPathComponent(moveRoot ? "OriginalRoot" : "OriginalReports")
            try writeUTF8("# Notes", to: "readme.md", in: root)
            try writeUTF8("<p>Original</p>", to: "Reports/old.html", in: root)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let hooks = MCPFileAccess.TestHooks(afterOpenDirectory: { relativePath in
                guard relativePath == "Reports" else { return }
                do {
                    try FileManager.default.moveItem(at: original, to: moved)
                    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
                    try Data("new".utf8).write(to: original.appendingPathComponent("replacement.md"))
                } catch { XCTFail("Could not prepare the replacement folder: \(error)") }
            })
            XCTAssertThrowsError(try ExclusionInventory.load(library, hooks: hooks)) { error in
                XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: library.id))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        }
    }

    func testExclusionInventoryPreservesLocalCaseRulesAndSkipsHiddenPackagesAndSymlinks() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library")
        try writeUTF8("One", to: "Reports/Plan.md", in: root)
        try writeUTF8("Two", to: "Report.html", in: root)
        try writeUTF8("Hidden", to: ".hidden/secret.md", in: root)
        try writeUTF8("Package", to: "Notes.app/private.md", in: root)
        try writeUTF8("Retained", to: "private/draft.md", in: root)
        let other = try writeUTF8("Outside", to: "external.md", in: workspace)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.md"), withDestinationURL: other)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["private", "reports", "report.html"])
        let catalog = try LibraryFileSystem.scanLibrary(library).get().map(\.relativePath).sorted()
        XCTAssertEqual(catalog, ["Report.html", "Reports/Plan.md"])
        let inventory = try await ExclusionInventory.load(library)
        let impact = try await inventory.impact(saved: library.exclusions, proposed: library.exclusions + ["*"])
        XCTAssertEqual(impact.newlyExcluded.sample, catalog)

        let pinned = try MCPFileAccess.openPinnedRoot(for: library)
        defer { pinned.close() }
        let agentFiles = try MCPFileAccess.discoverDocuments(under: pinned, exclusions: library.exclusions)
        XCTAssertEqual(agentFiles.map(\.relativePath), pinned.isCaseSensitiveVolume ? catalog : [])
        let baseline = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["private"])
        let before = try await ExclusionInventory.load(baseline)
        let edit = try await before.impact(saved: baseline.exclusions, proposed: library.exclusions)
        XCTAssertEqual(edit.remaining, 2)
        XCTAssertEqual(edit.additionalAgentExclusions.sample, pinned.isCaseSensitiveVolume ? [] : catalog)
    }

    func testDirectoryDiscoveryFailsClosedWhenSubdirectoryOrRootMovesBeyondRoot() throws {
        let workspace = try makeTempDirectory(prefix: "MCPDirEscape")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outside = workspace.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        try writeUTF8("# Top\n", to: "top.md", in: root)
        try writeUTF8("# Sub Escaping\n", to: "sub/secret.md", in: root)
        try writeUTF8("# Sub Excluded\n", to: "sub2/hidden.md", in: root)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("SecretDir", isDirectory: true),
            withIntermediateDirectories: true
        )

        let library = LibraryRecord(
            displayName: "Lib",
            rootPath: root.path,
            exclusions: LibraryRecord.defaultExclusions + ["SecretDir"]
        )

        // 1. Subdirectory moved outside root AND another subdirectory moved into excluded dir mid-discovery
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let subURL = root.appendingPathComponent("sub", isDirectory: true)
            let sub2URL = root.appendingPathComponent("sub2", isDirectory: true)
            let escapedSubDest = outside.appendingPathComponent("escaped-sub", isDirectory: true)
            let excludedSubDest = root.appendingPathComponent("SecretDir/sub2", isDirectory: true)

            let hooks = MCPFileAccess.TestHooks(
                afterOpenDirectory: { relDir in
                    if relDir == "sub" {
                        try? FileManager.default.moveItem(at: subURL, to: escapedSubDest)
                    } else if relDir == "sub2" {
                        try? FileManager.default.moveItem(at: sub2URL, to: excludedSubDest)
                    }
                }
            )

            let discovered = try MCPFileAccess.discoverDocuments(
                under: pinnedRoot,
                exclusions: library.exclusions,
                hooks: hooks
            )
            XCTAssertEqual(discovered.map(\.relativePath), ["top.md"])
        }

        // 2. Child directory F_GETPATH returns nil -> skipped (fail closed)
        try writeUTF8("# Good Child\n", to: "child/doc.md", in: root)
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let rootFD = pinnedRoot.fd
            let hooks = MCPFileAccess.TestHooks(
                realPathForFD: { fd in
                    fd == rootFD ? MCPFileAccess.realPathForFD(fd) : nil
                }
            )
            let discovered = try MCPFileAccess.discoverDocuments(
                under: pinnedRoot,
                exclusions: library.exclusions,
                hooks: hooks
            )
            XCTAssertEqual(discovered.map(\.relativePath), ["top.md"])
        }

        // 3. Pinned root itself moves beyond its authorized path mid-discovery -> throws libraryUnavailable
        do {
            let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
            defer { pinnedRoot.close() }
            let movedRootDest = outside.appendingPathComponent("moved-root", isDirectory: true)
            let hooks = MCPFileAccess.TestHooks(
                afterOpenDirectory: { relDir in
                    if relDir == "child" {
                        try? FileManager.default.moveItem(at: root, to: movedRootDest)
                    }
                }
            )
            XCTAssertThrowsError(
                try MCPFileAccess.discoverDocuments(
                    under: pinnedRoot,
                    exclusions: library.exclusions,
                    hooks: hooks
                )
            ) { error in
                XCTAssertEqual(error as? MCPReadError, .libraryUnavailable(libraryID: library.id))
                assertNoHostPathLeak(error, forbiddenSubstrings: [workspace.path, outside.path, movedRootDest.path])
            }
        }
    }
}
