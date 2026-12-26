import Darwin
import Foundation
@testable import NeonInkCore
import os
import XCTest

final class LibraryAndNavigationTests: XCTestCase {
    // MARK: - Helpers

    private struct DirectoryEntrySnapshot: Equatable {
        let isDirectory: Bool
        let size: Int64
        let sha256Hex: String?
    }

    private func makeTempDirectory(prefix: String = "NeonInkTests") throws -> URL {
        let base = FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeUTF8(_ content: String, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(content.utf8)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Captures a complete recursive inventory (including hidden files and symlinks) with SHA-256 digests
    /// so tests can prove Neon Ink performs zero writes inside user library folders.
    private func snapshotDirectoryInventory(at root: URL) throws -> [String: DirectoryEntrySnapshot] {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: root)
        let rootCount = canonicalRoot.pathComponents.count
        var inventory: [String: DirectoryEntrySnapshot] = [:]

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            XCTFail("Failed to enumerate directory at \(canonicalRoot.path)")
            return [:]
        }

        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let relPath = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            guard !relPath.isEmpty else { continue }

            if values.isSymbolicLink == true {
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                let digest = DocumentRevisionHasher.sha256Hex(data: Data(destination.utf8))
                inventory[relPath] = DirectoryEntrySnapshot(isDirectory: false, size: Int64(destination.utf8.count), sha256Hex: "symlink:\(digest)")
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

    // MARK: - Multi-Library Scan, Zero Writes, and Quick Open Disambiguation

    func testMultiLibraryScanZeroWritesAndQuickOpenDisambiguation() throws {
        let workspace = try makeTempDirectory(prefix: "MultiLibrary")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha Index\n\nPrimary landing note.\n", to: "Index.md", in: alphaRoot)
        _ = try writeUTF8("# Alpha Survey Guide\n\nField notes.\n", to: "survey/Guide.md", in: alphaRoot)
        _ = try writeUTF8("# Alpha Archived Index\n\nOlder index.\n", to: "archive/Index.md", in: alphaRoot)

        _ = try writeUTF8("# Beta Index\n\nSecond workspace landing note.\n", to: "Index.md", in: betaRoot)
        _ = try writeUTF8("# Beta Survey Guide\n\nSecond field notes.\n", to: "survey/Guide.md", in: betaRoot)
        _ = try writeUTF8("# Beta Only\n\nUnique beta document.\n", to: "UniqueBeta.md", in: betaRoot)

        let alphaBefore = try snapshotDirectoryInventory(at: alphaRoot)
        let betaBefore = try snapshotDirectoryInventory(at: betaRoot)

        let alphaLib = LibraryRecord(displayName: "Alpha Docs", rootPath: alphaRoot.path)
        let betaLib = LibraryRecord(displayName: "Beta Docs", rootPath: betaRoot.path)

        let alphaItems = try LibraryFileSystem.scanLibrary(alphaLib).get()
        let betaItems = try LibraryFileSystem.scanLibrary(betaLib).get()

        XCTAssertEqual(alphaItems.map(\.relativePath), ["archive/Index.md", "Index.md", "survey/Guide.md"])
        XCTAssertEqual(betaItems.map(\.relativePath), ["Index.md", "survey/Guide.md", "UniqueBeta.md"])

        let docsByLibrary: [UUID: [DocumentItem]] = [
            alphaLib.id: alphaItems,
            betaLib.id: betaItems
        ]

        // Scoped to Alpha: "Index.md" is duplicated within Alpha (distinct relative paths),
        // while "Guide.md" appears only once in Alpha.
        let alphaIndexResults = QuickOpenEngine.search(
            query: "Index.md",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: alphaLib.id
        )
        XCTAssertEqual(alphaIndexResults.count, 2)
        XCTAssertTrue(alphaIndexResults.allSatisfy { $0.libraryName == "Alpha Docs" })
        XCTAssertTrue(alphaIndexResults.allSatisfy { $0.isDuplicateFileName })
        XCTAssertEqual(Set(alphaIndexResults.map(\.item.relativePath)), ["Index.md", "archive/Index.md"])

        let alphaGuideResults = QuickOpenEngine.search(
            query: "Guide.md",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: alphaLib.id
        )
        XCTAssertEqual(alphaGuideResults.count, 1)
        XCTAssertEqual(alphaGuideResults.first?.libraryName, "Alpha Docs")
        XCTAssertEqual(alphaGuideResults.first?.item.relativePath, "survey/Guide.md")
        XCTAssertEqual(alphaGuideResults.first?.isDuplicateFileName, false)

        // Across All Libraries: both "Guide.md" and "Index.md" are flagged as duplicate filenames
        // and distinguished by libraryName + relativePath + unique DocumentID.
        let allGuideResults = QuickOpenEngine.search(
            query: "Guide.md",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: nil
        )
        XCTAssertEqual(allGuideResults.count, 2)
        XCTAssertTrue(allGuideResults.allSatisfy { $0.isDuplicateFileName })
        XCTAssertEqual(Set(allGuideResults.map(\.libraryName)), ["Alpha Docs", "Beta Docs"])
        XCTAssertEqual(Set(allGuideResults.map(\.item.relativePath)), ["survey/Guide.md"])
        XCTAssertEqual(Set(allGuideResults.map(\.id)).count, 2)

        let allIndexResults = QuickOpenEngine.search(
            query: "Index.md",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: nil
        )
        XCTAssertEqual(allIndexResults.count, 3)
        XCTAssertTrue(allIndexResults.allSatisfy { $0.isDuplicateFileName })
        let disambiguators = Set(allIndexResults.map { "\($0.libraryName)::\($0.item.relativePath)" })
        XCTAssertEqual(disambiguators, [
            "Alpha Docs::Index.md",
            "Alpha Docs::archive/Index.md",
            "Beta Docs::Index.md"
        ])

        // Multi-token query combining library name + filename narrows to Beta's Guide.md.
        let betaScopedQuery = QuickOpenEngine.search(
            query: "beta guide",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: nil
        )
        XCTAssertEqual(betaScopedQuery.first?.libraryName, "Beta Docs")
        XCTAssertEqual(betaScopedQuery.first?.item.relativePath, "survey/Guide.md")

        // Empty query across all libraries lists everything with accurate duplicate indicators.
        let emptyResults = QuickOpenEngine.search(
            query: "",
            libraries: [alphaLib, betaLib],
            documentsByLibrary: docsByLibrary,
            scopeLibraryID: nil
        )
        XCTAssertEqual(emptyResults.count, 6)
        let uniqueBeta = emptyResults.first { $0.item.fileName == "UniqueBeta.md" }
        XCTAssertEqual(uniqueBeta?.isDuplicateFileName, false)

        // Verify zero writes inside either library folder (exact directory inventory & SHA-256 match).
        let alphaAfter = try snapshotDirectoryInventory(at: alphaRoot)
        let betaAfter = try snapshotDirectoryInventory(at: betaRoot)
        XCTAssertEqual(alphaBefore, alphaAfter, "Alpha library folder must remain completely untouched.")
        XCTAssertEqual(betaBefore, betaAfter, "Beta library folder must remain completely untouched.")
    }

    // MARK: - Overlap Detection

    func testOverlapDetectionCoversDuplicateNestedEnclosingAndSymlink() throws {
        let workspace = try makeTempDirectory(prefix: "Overlap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let parentDir = workspace.appendingPathComponent("Projects", isDirectory: true)
        let existingRoot = parentDir.appendingPathComponent("MainLib", isDirectory: true)
        let nestedDir = existingRoot.appendingPathComponent("survey/deep", isDirectory: true)
        let siblingDir = parentDir.appendingPathComponent("SiblingLib", isDirectory: true)
        let symlinkToExisting = workspace.appendingPathComponent("MainLibAlias", isDirectory: true)

        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkToExisting, withDestinationURL: existingRoot)

        let existingLib = LibraryRecord(displayName: "MainLib", rootPath: existingRoot.path)

        // 1. Exact duplicate path
        let exactOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: existingRoot,
            existingLibraries: [existingLib]
        )
        XCTAssertEqual(exactOverlap, .exactDuplicate(existing: existingLib))

        // 2. Exact duplicate via symlink pointing to the same directory
        let symlinkOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: symlinkToExisting,
            existingLibraries: [existingLib]
        )
        XCTAssertEqual(symlinkOverlap, .exactDuplicate(existing: existingLib))

        // 3. Nested subfolder inside existing library returns accurate relative subpath
        let nestedOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: existingRoot.appendingPathComponent("survey", isDirectory: true),
            existingLibraries: [existingLib]
        )
        XCTAssertEqual(nestedOverlap, .insideExisting(existing: existingLib, relativeSubpath: "survey"))

        let deepNestedOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: nestedDir,
            existingLibraries: [existingLib]
        )
        XCTAssertEqual(deepNestedOverlap, .insideExisting(existing: existingLib, relativeSubpath: "survey/deep"))

        // 4. Enclosing parent folder
        let enclosingOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: parentDir,
            existingLibraries: [existingLib]
        )
        XCTAssertEqual(enclosingOverlap, .enclosesExisting(existing: existingLib))

        // 5. Unrelated sibling folder has no overlap
        let siblingOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: siblingDir,
            existingLibraries: [existingLib]
        )
        XCTAssertNil(siblingOverlap)

        // 6. Ignoring existing library ID suppresses overlap against itself
        let ignoredOverlap = LibraryFileSystem.detectOverlap(
            candidateURL: existingRoot,
            existingLibraries: [existingLib],
            ignoringLibraryID: existingLib.id
        )
        XCTAssertNil(ignoredOverlap)

        // 7. Overlap explanations match plain-language guidance for open and reconnect flows
        XCTAssertEqual(
            nestedOverlap?.explanation,
            "“survey” is already in “MainLib”. We’ve opened it there."
        )
        XCTAssertEqual(
            nestedOverlap?.explanation(canOpenSubpath: false),
            "This folder is already in “MainLib”. We’ve opened “MainLib”."
        )
        XCTAssertEqual(
            enclosingOverlap?.explanation,
            "This folder already contains “MainLib”. We opened that library. To add another, choose a separate folder."
        )
        XCTAssertEqual(
            nestedOverlap?.reconnectExplanation,
            "“survey” is already in “MainLib”. Choose a separate folder to reconnect."
        )
        XCTAssertEqual(
            enclosingOverlap?.reconnectExplanation,
            "This folder already contains “MainLib”. Choose a separate folder to reconnect."
        )
    }

    // MARK: - Symlink Escape & Path Traversal Rejection

    func testRootRelativeImageWithLeadingCombiningMarkUsesLibraryRoot() throws {
        let root = try makeTempDirectory(prefix: "ImagePaths").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let guide = try writeUTF8("# Guide", to: "Trips/Guide.md", in: root)
        let image = try writeUTF8("Root", to: "\u{0301}Photo.png", in: root)
        _ = try writeUTF8("Nested", to: "Trips/\u{0301}Photo.png", in: root)
        let target = LibraryFileSystem.resolveLocalAssetURL(source: "/%CC%81Photo.png", relativeTo: guide, in: root)
        XCTAssertEqual(target?.path, image.path)
    }

    func testSymlinkEscapeAndPathTraversalRejection() throws {
        let workspace = try makeTempDirectory(prefix: "Security")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let indexURL = try writeUTF8("# Index\n", to: "Index.md", in: libraryRoot)
        let guideURL = try writeUTF8("# Guide\n", to: "survey/Guide.md", in: libraryRoot)
        let localAssetURL = try writeUTF8("fake-image-bytes", to: "assets/diagram.png", in: libraryRoot)

        let secretDocURL = try writeUTF8("# Secret\n", to: "secret.md", in: outsideDir)
        let secretAssetURL = try writeUTF8("secret-image", to: "secret.png", in: outsideDir)

        // Symlinks inside library pointing outside libraryRoot
        let symlinkDoc = libraryRoot.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: symlinkDoc, withDestinationURL: secretDocURL)

        let symlinkAsset = libraryRoot.appendingPathComponent("survey/escape.png")
        try FileManager.default.createSymbolicLink(at: symlinkAsset, withDestinationURL: secretAssetURL)

        let symlinkDir = libraryRoot.appendingPathComponent("dir-escape")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: outsideDir)

        let library = LibraryRecord(displayName: "SafeLib", rootPath: libraryRoot.path)
        let indexID = DocumentID(libraryID: library.id, relativePath: "Index.md")
        let guideID = DocumentID(libraryID: library.id, relativePath: "survey/Guide.md")

        // resolveDocumentURL: valid vs traversal vs symlink escape
        XCTAssertEqual(
            LibraryFileSystem.resolveDocumentURL(relativePath: "Index.md", in: libraryRoot)?.path,
            indexURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "../Outside/secret.md", in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "survey/../../Outside/secret.md", in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "/etc/hosts", in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "escape.md", in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "dir-escape/secret.md", in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveDocumentURL(relativePath: "survey", in: libraryRoot))

        for (href, name) in [("Chart%231.png?size=2", "Chart#1.png"), ("img%3F.png#view", "img?.png")] {
            try Data().write(to: libraryRoot.appendingPathComponent(name))
            XCTAssertEqual(LibraryFileSystem.resolveLocalAssetURL(source: href, relativeTo: indexURL, in: libraryRoot)?.lastPathComponent, name)
        }
        for href in ["#assets/diagram.png", "?assets/diagram.png"] {
            XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: href, relativeTo: indexURL, in: libraryRoot))
        }

        // resolveLocalAssetURL: valid vs traversal vs symlink escape vs disallowed schemes
        XCTAssertEqual(
            LibraryFileSystem.resolveLocalAssetURL(source: "assets/diagram.png", relativeTo: indexURL, in: libraryRoot)?.path,
            localAssetURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertEqual(
            LibraryFileSystem.resolveLocalAssetURL(source: "../assets/diagram.png", relativeTo: guideURL, in: libraryRoot)?.path,
            localAssetURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertEqual(
            LibraryFileSystem.resolveLocalAssetURL(source: "/assets/diagram.png", relativeTo: guideURL, in: libraryRoot)?.path,
            localAssetURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "../Outside/secret.png", relativeTo: indexURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "../../Outside/secret.png", relativeTo: guideURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "escape.png", relativeTo: guideURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "dir-escape/secret.png", relativeTo: indexURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "https://example.com/diagram.png", relativeTo: indexURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "javascript:alert(1)", relativeTo: indexURL, in: libraryRoot))
        XCTAssertNil(LibraryFileSystem.resolveLocalAssetURL(source: "data:image/png;base64,AAAA", relativeTo: indexURL, in: libraryRoot))

        // resolveLink: traversal, symlink escape, and unsafe schemes are blocked
        if case .blocked = LibraryFileSystem.resolveLink(href: "../Outside/secret.md", from: indexID, in: library) {
            // expected
        } else {
            XCTFail("Expected traversal link from root to be blocked.")
        }

        if case .blocked = LibraryFileSystem.resolveLink(href: "../../Outside/secret.md", from: guideID, in: library) {
            // expected
        } else {
            XCTFail("Expected traversal link from subdirectory to be blocked.")
        }

        if case .blocked = LibraryFileSystem.resolveLink(href: "escape.md", from: indexID, in: library) {
            // expected
        } else {
            XCTFail("Expected symlink escape link to be blocked.")
        }

        if case .blocked = LibraryFileSystem.resolveLink(href: "dir-escape/secret.md", from: indexID, in: library) {
            // expected
        } else {
            XCTFail("Expected directory symlink escape link to be blocked.")
        }

        if case .blocked = LibraryFileSystem.resolveLink(href: "javascript:alert(1)", from: indexID, in: library) {
            // expected
        } else {
            XCTFail("Expected javascript: link to be blocked.")
        }

        if case .blocked = LibraryFileSystem.resolveLink(href: "file:///etc/passwd", from: indexID, in: library) {
            // expected
        } else {
            XCTFail("Expected file: link to be blocked.")
        }
    }

    // MARK: - Relative Link Resolution

    func testRelativeLinkResolution() throws {
        let root = try makeTempDirectory(prefix: "LinkResolution")
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try writeUTF8("# Index\n\n## Section\n", to: "Index.md", in: root)
        _ = try writeUTF8("# Guide\n\n## Deep Dive\n", to: "survey/Guide.md", in: root)

        let library = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let indexID = DocumentID(libraryID: library.id, relativePath: "Index.md")
        let guideID = DocumentID(libraryID: library.id, relativePath: "survey/Guide.md")

        // Same-document #anchor
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "#section", from: indexID, in: library),
            .internalAnchor(fragment: "section")
        )
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "#deep%20dive", from: guideID, in: library),
            .internalAnchor(fragment: "deep dive")
        )

        // Direct relative document link
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "survey/Guide.md", from: indexID, in: library),
            .libraryDocument(guideID, fragment: nil)
        )

        // Parent-relative document link with fragment
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "../Index.md#section", from: guideID, in: library),
            .libraryDocument(indexID, fragment: "section")
        )

        // Implicit .md extension (with and without fragment)
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "survey/Guide", from: indexID, in: library),
            .libraryDocument(guideID, fragment: nil)
        )
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "../Index#section", from: guideID, in: library),
            .libraryDocument(indexID, fragment: "section")
        )

        // External https:// link
        let expectedExternal = URL(string: "https://example.com/reference")!
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "https://example.com/reference", from: indexID, in: library),
            .external(expectedExternal)
        )

        // Missing file inside library
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "survey/DoesNotExist.md", from: indexID, in: library),
            .missing(path: "survey/DoesNotExist.md")
        )
    }

    // MARK: - Default Exclusions & Folder Tree

    func testDefaultExclusionsSkippedDuringScan() throws {
        let root = try makeTempDirectory(prefix: "Exclusions")
        defer { try? FileManager.default.removeItem(at: root) }

        let indexURL = try writeUTF8("# Root Index\n", to: "Index.md", in: root)
        _ = try writeUTF8("# Guide\n", to: "docs/Guide.md", in: root)
        _ = try writeUTF8("<html><body>Report</body></html>", to: "docs/Report.html", in: root)
        _ = try writeUTF8("plain text ignored", to: "docs/notes.txt", in: root)

        // Excluded directories and hidden files
        _ = try writeUTF8("# Package README\n", to: "node_modules/pkg/README.md", in: root)
        _ = try writeUTF8("# Build Artifact\n", to: "build/generated.md", in: root)
        _ = try writeUTF8("# Git Note\n", to: ".git/info.md", in: root)
        _ = try writeUTF8("# Hidden File\n", to: ".hidden.md", in: root)
        _ = try writeUTF8("# Hidden Dir Note\n", to: ".secret/Note.md", in: root)
        _ = try writeUTF8("# SwiftPM Build\n", to: ".build/output.md", in: root)

        // Symlinked file inside library is also skipped during scan
        let symlinkedNote = root.appendingPathComponent("linked-index.md")
        try FileManager.default.createSymbolicLink(at: symlinkedNote, withDestinationURL: indexURL)

        let library = LibraryRecord(displayName: "Filtered", rootPath: root.path)
        let scanned = try LibraryFileSystem.scanLibrary(library).get()

        XCTAssertEqual(scanned.map(\.relativePath), [
            "docs/Guide.md",
            "docs/Report.html",
            "Index.md"
        ])
        XCTAssertEqual(scanned.first { $0.relativePath == "docs/Report.html" }?.format, .html)
        XCTAssertEqual(scanned.first { $0.relativePath == "docs/Guide.md" }?.format, .markdown)
    }

    func testBuildFolderTreeAccurateNestedCounts() {
        let libID = UUID()
        let paths = [
            "Index.md",
            "docs/Overview.md",
            "docs/api/Auth.md",
            "docs/api/Tokens.md",
            "docs/guides/GettingStarted.md",
            "docs/guides/advanced/Tuning.md",
            "reports/Q1.html"
        ]

        let items = paths.map { relPath -> DocumentItem in
            let docID = DocumentID(libraryID: libID, relativePath: relPath)
            let fileName = docID.fileName
            let title = (fileName as NSString).deletingPathExtension
            return DocumentItem(
                id: docID,
                title: title,
                fileName: fileName,
                relativePath: relPath,
                directoryPath: docID.directoryPath,
                format: docID.format,
                fileSize: 128,
                modifiedAt: nil
            )
        }

        let tree = LibraryFileSystem.buildFolderTree(for: libID, from: items)
        XCTAssertEqual(tree.map(\.name), ["docs", "reports"])

        guard let docsNode = tree.first(where: { $0.name == "docs" }),
              let reportsNode = tree.first(where: { $0.name == "reports" }) else {
            XCTFail("Expected 'docs' and 'reports' top-level folder nodes.")
            return
        }

        XCTAssertEqual(docsNode.relativePath, "docs")
        XCTAssertEqual(docsNode.documentCount, 5)
        XCTAssertEqual(docsNode.children.map(\.name), ["api", "guides"])

        let apiNode = docsNode.children[0]
        XCTAssertEqual(apiNode.relativePath, "docs/api")
        XCTAssertEqual(apiNode.documentCount, 2)
        XCTAssertTrue(apiNode.children.isEmpty)

        let guidesNode = docsNode.children[1]
        XCTAssertEqual(guidesNode.relativePath, "docs/guides")
        XCTAssertEqual(guidesNode.documentCount, 2)
        XCTAssertEqual(guidesNode.children.map(\.name), ["advanced"])
        XCTAssertEqual(guidesNode.children.first?.relativePath, "docs/guides/advanced")
        XCTAssertEqual(guidesNode.children.first?.documentCount, 1)

        XCTAssertEqual(reportsNode.relativePath, "reports")
        XCTAssertEqual(reportsNode.documentCount, 1)
        XCTAssertTrue(reportsNode.children.isEmpty)
    }

    func testPersistenceSkipsUnchangedSavesOnlyWhileItsFileIsCurrent() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceUnchanged")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("state.json")
        let notes = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let books = LibraryRecord(displayName: "Books", rootPath: "/tmp/Books")
        let store = PersistenceStore(fileURL: url)
        func fileNumber() throws -> UInt64 {
            try XCTUnwrap((FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value)
        }

        XCTAssertNil(store.unchangedLibraries)
        try store.save(AppStateSnapshot(libraries: [notes]))
        try requireWriteCounter(at: url)
        let first = try fileNumber()
        try store.save(AppStateSnapshot(libraries: [notes]))
        XCTAssertEqual(try fileNumber(), first)
        XCTAssertEqual(store.unchangedLibraries, [notes])

        // Someone else's version is never mistaken for ours, and saving ours again replaces it.
        try PersistenceStore(fileURL: url).save(AppStateSnapshot(libraries: [notes, books]))
        XCTAssertNil(store.unchangedLibraries)
        try store.save(AppStateSnapshot(libraries: [notes]))
        XCTAssertEqual(PersistenceStore(fileURL: url).load().libraries, [notes])
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(store.unchangedLibraries)
        try store.save(AppStateSnapshot(libraries: [notes]))
        XCTAssertEqual(PersistenceStore(fileURL: url).load().libraries, [notes])
    }

    /// Without a write counter an in-place edit could go unnoticed, so every save is written.
    private func requireWriteCounter(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard DocumentFileStat.read(handle.fileDescriptor)?.version.hasWriteGeneration == true else {
            throw XCTSkip("This volume has no write counter.")
        }
    }

    func testOverlappingSavesNeverPairOneSnapshotWithTheOthersFile() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceOverlap")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("state.json")
        let first = AppStateSnapshot(libraries: [LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")])
        let second = AppStateSnapshot(libraries: [LibraryRecord(displayName: "Books", rootPath: "/tmp/Books")])
        let overlap = OSAllocatedUnfairLock<PersistenceStore?>(initialState: nil)
        let store = PersistenceStore(fileURL: url, beforeRememberingForTesting: {
            let store = overlap.withLock { store in defer { store = nil }; return store }
            try? store?.save(second)
        })
        try store.save(first)
        try requireWriteCounter(at: url)
        XCTAssertEqual(store.unchangedLibraries, first.libraries)

        // The second save lands after the first was found unchanged.
        overlap.withLock { $0 = store }
        try store.save(first)
        XCTAssertEqual(store.unchangedLibraries, second.libraries)
        XCTAssertEqual(PersistenceStore(fileURL: url).load(), second)
        try store.save(first)
        XCTAssertEqual(PersistenceStore(fileURL: url).load(), first)
    }

    func testInPlaceEditThatRestoresSizeAndDateIsStillSavedOver() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceInPlace")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("state.json")
        let ours = AppStateSnapshot(libraries: [LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")])
        let store = PersistenceStore(fileURL: url)
        try store.save(ours)
        try requireWriteCounter(at: url)
        XCTAssertNotNil(store.unchangedLibraries)

        var before = stat()
        XCTAssertEqual(lstat(url.path, &before), 0)
        let text = try String(contentsOf: url, encoding: .utf8)
        let edited = text.replacingOccurrences(of: "\"Notes\"", with: "\"Books\"")
        XCTAssertNotEqual(edited, text)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(edited.utf8))
        try handle.close()
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, [before.st_atimespec, before.st_mtimespec], 0), 0)
        var after = stat()
        XCTAssertEqual(lstat(url.path, &after), 0)
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(after.st_size, before.st_size)
        XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)

        XCTAssertNil(store.unchangedLibraries)
        XCTAssertEqual(store.registeredLibraries()?.map(\.displayName), ["Books"])
        try store.save(ours)
        XCTAssertEqual(PersistenceStore(fileURL: url).load(), ours)
    }

    func testReplacementDuringLoadOrSaveIsNotMistakenForOurs() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceRace")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("state.json")
        let ours = AppStateSnapshot(libraries: [LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")])
        let theirs = AppStateSnapshot(libraries: [LibraryRecord(displayName: "Books", rootPath: "/tmp/Books")])
        let undisturbed = PersistenceStore(fileURL: url)
        try undisturbed.save(ours)
        try requireWriteCounter(at: url)
        XCTAssertNotNil(undisturbed.unchangedLibraries)
        let store = PersistenceStore(fileURL: url, beforeRememberingForTesting: {
            try? PersistenceStore(fileURL: url).save(theirs)
        })
        XCTAssertEqual(store.loadResult(), .loaded(ours))
        XCTAssertNil(store.unchangedLibraries)
        try store.save(ours)
        XCTAssertNil(store.unchangedLibraries, "Their file landed right after ours.")
        XCTAssertEqual(PersistenceStore(fileURL: url).load(), theirs)
    }

    func testInvalidSnapshotIsNeverRememberedAsValid() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceInvalidSave")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let notes = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        var future = AppStateSnapshot(libraries: [notes])
        future.schemaVersion = AppStateSnapshot.currentSchemaVersion + 1
        for (name, snapshot) in [("future", future), ("duplicate", AppStateSnapshot(libraries: [notes, notes]))] {
            let store = PersistenceStore(fileURL: workspace.appendingPathComponent("\(name).json"))
            try store.save(snapshot)
            XCTAssertNil(store.unchangedLibraries, name)
            XCTAssertNil(store.registeredLibraries(), name)
            XCTAssertEqual(store.loadResult(), .invalid, name)
        }
    }

    func testRegisteredLibrariesFollowTheSameRulesAsAFullLoad() throws {
        let workspace = try makeTempDirectory(prefix: "PersistenceValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let url = workspace.appendingPathComponent("state.json")
        let notes = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let store = PersistenceStore(fileURL: url)
        XCTAssertNil(store.registeredLibraries())

        try store.save(AppStateSnapshot(libraries: [notes]))
        let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let library = try XCTUnwrap((valid["libraries"] as? [Any])?.first)
        let cases: [(String, [String: Any], Bool)] = [
            ("current", [:], true), ("no version", ["schemaVersion": NSNull()], true),
            ("version zero", ["schemaVersion": 0], false), ("future version", ["schemaVersion": 9999], false),
            ("boolean version", ["schemaVersion": true], false), ("text version", ["schemaVersion": "1"], false),
            ("duplicate libraries", ["libraries": [library, library]], false), ("libraries not a list", ["libraries": "Notes"], false),
            ("damaged baselines", ["libraryBaselines": "Notes"], false)
        ]
        for (name, changes, isValid) in cases {
            var object = valid.merging(changes) { $1 }
            if name == "no version" { object["schemaVersion"] = nil }
            try JSONSerialization.data(withJSONObject: object).write(to: url)
            XCTAssertEqual(store.registeredLibraries(), isValid ? [notes] : nil, name)
            if case .loaded(let snapshot) = store.loadResult() {
                XCTAssertTrue(isValid, name)
                XCTAssertEqual(snapshot.libraries, [notes], name)
            } else {
                XCTAssertFalse(isValid, name)
            }
        }
    }

    // MARK: - PersistenceStore Round-Trip Strictly Outside Libraries

    func testPersistenceStoreRoundTripStrictlyOutsideLibraries() throws {
        let workspace = try makeTempDirectory(prefix: "Persistence")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libARoot = workspace.appendingPathComponent("LibA", isDirectory: true)
        let libBRoot = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupportRoot = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libARoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libBRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Lib A Index\n", to: "Index.md", in: libARoot)
        _ = try writeUTF8("# Lib B Guide\n", to: "survey/Guide.md", in: libBRoot)

        let libABefore = try snapshotDirectoryInventory(at: libARoot)
        let libBBefore = try snapshotDirectoryInventory(at: libBRoot)

        let anchorA = ReadingAnchor(
            headingPath: ["Lib A Index", "Details"],
            snippet: "Alpha paragraph snippet",
            characterOffset: 184,
            scrollFraction: 0.42
        )
        let anchorB = ReadingAnchor(
            headingPath: ["Lib B Guide", "Metrics"],
            snippet: "Beta telemetry reading",
            characterOffset: 612,
            scrollFraction: 0.77
        )

        let libA = LibraryRecord(
            displayName: "Library A",
            rootPath: libARoot.path,
            lastDocumentPath: "Index.md",
            readingPositions: ["Index.md": anchorA]
        )
        let libB = LibraryRecord(
            displayName: "Library B",
            rootPath: libBRoot.path,
            lastDocumentPath: "survey/Guide.md",
            readingPositions: ["survey/Guide.md": anchorB]
        )

        let customTheme = ThemeDefinition(
            id: "custom-midnight-mint",
            name: "Midnight Mint",
            appearance: .dark,
            group: .custom,
            basePaletteID: "midnight",
            overrides: [
                .accent: HexColor("#44E0B5")!,
                .link: HexColor("#62F0C8")!
            ]
        )

        let appearance = AppearancePreferences(
            mode: .dark,
            selectedLightThemeID: "parchment",
            selectedDarkThemeID: customTheme.id,
            useExtendedLightPalette: true,
            useExtendedDarkPalette: true,
            customThemes: [customTheme],
            typography: ReadingTypographySettings(
                typeface: .newYorkSerif,
                fontSize: 18,
                lineSpacingMultiple: 1.65,
                columnWidth: 660
            )
        )

        let snapshot = AppStateSnapshot(
            libraries: [libA, libB],
            selectedSidebar: .folder(libraryID: libB.id, relativePath: "survey"),
            currentDocument: DocumentID(libraryID: libB.id, relativePath: "survey/Guide.md"),
            appearance: appearance
        )

        let stateFileURL = appSupportRoot.appendingPathComponent("NeonInk/state.json", isDirectory: false)
        XCTAssertFalse(LibraryFileSystem.pathComponentsContain(root: libARoot, candidate: stateFileURL))
        XCTAssertFalse(LibraryFileSystem.pathComponentsContain(root: libBRoot, candidate: stateFileURL))

        let writer = PersistenceStore(fileURL: stateFileURL)
        try writer.save(snapshot)

        let reader = PersistenceStore(fileURL: stateFileURL)
        let loaded = reader.load()

        XCTAssertEqual(loaded, snapshot)
        XCTAssertEqual(loaded.libraries.count, 2)
        XCTAssertEqual(loaded.libraries[0].lastDocumentPath, "Index.md")
        XCTAssertEqual(loaded.libraries[1].lastDocumentPath, "survey/Guide.md")
        XCTAssertEqual(loaded.libraries[0].readingPositions["Index.md"], anchorA)
        XCTAssertEqual(loaded.libraries[1].readingPositions["survey/Guide.md"], anchorB)
        XCTAssertEqual(loaded.appearance, appearance)

        // Confirm zero writes inside either library directory
        XCTAssertEqual(libABefore, try snapshotDirectoryInventory(at: libARoot))
        XCTAssertEqual(libBBefore, try snapshotDirectoryInventory(at: libBRoot))
    }
}
