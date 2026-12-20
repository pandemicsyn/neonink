import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

final class DocumentReviewDiskVerifierTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "DocumentReviewDiskVerifierTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func sha256(_ text: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
    }

    private func assertUnavailableWithoutPathLeakage(
        _ result: LiveDiskVerificationResult,
        forbiddenSubstrings: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .unavailable(let reason) = result else {
            XCTFail("Expected .unavailable, got \(result)", file: file, line: line)
            return
        }
        XCTAssertFalse(reason.isEmpty, file: file, line: line)
        for forbidden in forbiddenSubstrings where !forbidden.isEmpty {
            XCTAssertFalse(
                reason.contains(forbidden),
                "Unavailable reason leaked path fragment '\(forbidden)': \(reason)",
                file: file,
                line: line
            )
        }
    }

    // MARK: - Safe Markdown, HTML, and /tmp System Alias

    func testSafeMarkdownHTMLAndTmpSystemAliasVerifyMatchingBytes() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewVerifierSafe")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let markdownText = "# Rollout Plan\n\nVerify live bytes before approval.\n"
        let htmlText = "<!doctype html><html><body><h1>Benchmark Report</h1></body></html>\n"
        _ = try writeUTF8(markdownText, to: "Plans/Rollout.md", in: libRoot)
        _ = try writeUTF8(htmlText, to: "Reports/Bench.html", in: libRoot)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let mdID = DocumentID(libraryID: library.id, relativePath: "Plans/Rollout.md")
        let htmlID = DocumentID(libraryID: library.id, relativePath: "Reports/Bench.html")
        let mdRev = sha256(markdownText)
        let htmlRev = sha256(htmlText)

        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: mdID, in: library, expectedRevision: mdRev),
            .matches(revision: mdRev, canonicalPath: "Plans/Rollout.md")
        )
        XCTAssertEqual(
            DocumentReviewDiskVerifier.verifySync(documentID: mdID, in: library, expectedRevision: mdRev),
            .matches(revision: mdRev)
        )
        let htmlResult = await DocumentReviewDiskVerifier.verifyOffMain(
            documentID: htmlID,
            in: library,
            expectedRevision: htmlRev
        )
        XCTAssertEqual(htmlResult, .matches(revision: htmlRev))

        // Valid /tmp macOS system alias continues to work without requiring MCP grants.
        let tmpDirName = "NeonInkReviewTmpAlias-\(UUID().uuidString)"
        let tmpRoot = URL(fileURLWithPath: "/tmp/\(tmpDirName)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let tmpText = "# Temp Library Doc\n"
        let tmpRev = sha256(tmpText)
        _ = try writeUTF8(tmpText, to: "Guide.md", in: tmpRoot)

        let tmpLibrary = LibraryRecord(displayName: "TmpLib", rootPath: "/tmp/\(tmpDirName)")
        let tmpDocID = DocumentID(libraryID: tmpLibrary.id, relativePath: "Guide.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: tmpDocID, in: tmpLibrary, expectedRevision: tmpRev),
            .matches(revision: tmpRev, canonicalPath: "Guide.md")
        )
        XCTAssertEqual(
            DocumentReviewDiskVerifier.verifySync(documentID: tmpDocID, in: tmpLibrary, expectedRevision: tmpRev),
            .matches(revision: tmpRev)
        )
    }

    // MARK: - Missing File and Revision Mismatch

    func testMissingFileAndStaleRevisionMismatch() throws {
        let workspace = try makeTempDirectory(prefix: "ReviewVerifierMismatch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let v1 = "# Draft v1\n"
        let v2 = "# Draft v2\n"
        _ = try writeUTF8(v2, to: "Docs/Plan.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "Docs/Plan.md")
        let missingID = DocumentID(libraryID: library.id, relativePath: "Docs/Missing.md")

        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: planID, in: library, expectedRevision: sha256(v1)),
            .staleOnDisk(liveRevision: sha256(v2), canonicalPath: "Docs/Plan.md")
        )
        XCTAssertEqual(
            DocumentReviewDiskVerifier.verifySync(documentID: planID, in: library, expectedRevision: sha256(v1)),
            .staleOnDisk(liveRevision: sha256(v2))
        )

        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: missingID, in: library, expectedRevision: sha256(v1)),
            .unavailable(.documentNotFound)
        )
        assertUnavailableWithoutPathLeakage(
            DocumentReviewDiskVerifier.verifySync(documentID: missingID, in: library, expectedRevision: sha256(v1)),
            forbiddenSubstrings: [workspace.path, libRoot.path, "/private/"]
        )
    }

    // MARK: - Strict ID, Path, Exclusions, Package, and Canonical Identity Policy

    func testRejectsLibraryMismatchInvalidExcludedPackageUnsupportedAndWrongCasePaths() throws {
        let workspace = try makeTempDirectory(prefix: "ReviewVerifierPolicy")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let content = "# Policy Check\n"
        let html = "<!doctype html><html><body><p>Package</p></body></html>"
        let contentRev = sha256(content)
        let htmlRev = sha256(html)

        _ = try writeUTF8(content, to: "Docs/Plan.md", in: libRoot)
        _ = try writeUTF8(content, to: ".hidden/Secret.md", in: libRoot)
        _ = try writeUTF8(content, to: "Drafts/Private.md", in: libRoot)
        _ = try writeUTF8(html, to: "Sample.bundle/report.html", in: libRoot)
        _ = try writeUTF8(html, to: "CustomPkg/report.html", in: libRoot)
        _ = try writeUTF8("plain text", to: "Docs/Notes.txt", in: libRoot)

        var customPkgURL = libRoot.appendingPathComponent("CustomPkg", isDirectory: true)
        var pkgValues = URLResourceValues()
        pkgValues.isPackage = true
        try customPkgURL.setResourceValues(pkgValues)

        let library = LibraryRecord(
            displayName: "Workspace",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["Drafts"]
        )
        let forbidden = [workspace.path, libRoot.path, "/private/", "CustomPkg", "Sample.bundle"]

        // Wrong library ID
        let wrongLibraryID = DocumentID(libraryID: UUID(), relativePath: "Docs/Plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: wrongLibraryID, in: library, expectedRevision: contentRev),
            .unavailable(.libraryMismatch)
        )

        // Invalid path traversal / backslash
        for invalidPath in ["../escape.md", "Docs\\Plan.md", "/abs.md", ""] {
            let invalidID = DocumentID(libraryID: library.id, relativePath: invalidPath)
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(documentID: invalidID, in: library, expectedRevision: contentRev),
                .unavailable(.invalidPath)
            )
        }

        // Hidden, excluded, UTI package, and Finder bundle-bit package
        for (excludedPath, rev) in [
            (".hidden/Secret.md", contentRev),
            ("Drafts/Private.md", contentRev),
            ("Sample.bundle/report.html", htmlRev),
            ("CustomPkg/report.html", htmlRev)
        ] {
            let id = DocumentID(libraryID: library.id, relativePath: excludedPath)
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(documentID: id, in: library, expectedRevision: rev),
                .unavailable(.excludedPath),
                "Expected excludedPath for \(excludedPath)"
            )
            assertUnavailableWithoutPathLeakage(
                DocumentReviewDiskVerifier.verifySync(documentID: id, in: library, expectedRevision: rev),
                forbiddenSubstrings: forbidden
            )
        }

        // Unsupported file extension
        let txtID = DocumentID(libraryID: library.id, relativePath: "Docs/Notes.txt")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: txtID, in: library, expectedRevision: sha256("plain text")),
            .unavailable(.unsupportedFileType)
        )

        // Canonical on-disk casing enforcement on case-insensitive volumes
        let isCaseSensitive = (try? libRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames) ?? false
        if !isCaseSensitive {
            let wrongCaseID = DocumentID(libraryID: library.id, relativePath: "docs/plan.md")
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(documentID: wrongCaseID, in: library, expectedRevision: contentRev),
                .unavailable(.canonicalPathMismatch)
            )
            assertUnavailableWithoutPathLeakage(
                DocumentReviewDiskVerifier.verifySync(documentID: wrongCaseID, in: library, expectedRevision: contentRev),
                forbiddenSubstrings: forbidden
            )
        }
    }

    // MARK: - Symlinked Root, Parent, Subdirectory, and Leaf Regressions

    func testRejectsSymlinkedRootParentSubdirectoryAndLeafWithoutPathLeakage() throws {
        let workspace = try makeTempDirectory(prefix: "ReviewVerifierSymlink")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let realParent = workspace.appendingPathComponent("RealParent", isDirectory: true)
        let realRoot = realParent.appendingPathComponent("RealLibrary", isDirectory: true)
        let outside = workspace.appendingPathComponent("OutsideSecret", isDirectory: true)
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let text = "# Verified Content\n"
        let rev = sha256(text)
        _ = try writeUTF8(text, to: "Docs/Plan.md", in: realRoot)
        let outsideFile = try writeUTF8(text, to: "Secret.md", in: outside)

        // Symlinked library root
        let linkedRoot = workspace.appendingPathComponent("LinkedRoot", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: realRoot)

        // Symlinked parent directory above library root
        let linkedParent = workspace.appendingPathComponent("LinkedParent", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: realParent)
        let rootUnderLinkedParent = linkedParent.appendingPathComponent("RealLibrary", isDirectory: true)

        // Symlinked intermediate directory and leaf file inside realRoot
        let linkedSubdir = realRoot.appendingPathComponent("LinkedDir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedSubdir, withDestinationURL: outside)
        let linkedLeaf = realRoot.appendingPathComponent("Docs/LinkedLeaf.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: linkedLeaf, withDestinationURL: outsideFile)

        let forbidden = [
            workspace.path,
            realParent.path,
            realRoot.path,
            outside.path,
            linkedRoot.path,
            linkedParent.path,
            "/private/"
        ]

        // 1. Symlinked library root must fail closed (regression for canonicalDirectoryURL).
        let linkedRootLibrary = LibraryRecord(displayName: "LinkedLib", rootPath: linkedRoot.path)
        let linkedRootDocID = DocumentID(libraryID: linkedRootLibrary.id, relativePath: "Docs/Plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: linkedRootDocID, in: linkedRootLibrary, expectedRevision: rev),
            .unavailable(.libraryUnavailable)
        )
        assertUnavailableWithoutPathLeakage(
            DocumentReviewDiskVerifier.verifySync(documentID: linkedRootDocID, in: linkedRootLibrary, expectedRevision: rev),
            forbiddenSubstrings: forbidden
        )

        // 2. Symlinked parent above library root must fail closed.
        let linkedParentLibrary = LibraryRecord(displayName: "ParentLinkLib", rootPath: rootUnderLinkedParent.path)
        let linkedParentDocID = DocumentID(libraryID: linkedParentLibrary.id, relativePath: "Docs/Plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(documentID: linkedParentDocID, in: linkedParentLibrary, expectedRevision: rev),
            .unavailable(.libraryUnavailable)
        )
        assertUnavailableWithoutPathLeakage(
            DocumentReviewDiskVerifier.verifySync(
                documentID: linkedParentDocID,
                in: linkedParentLibrary,
                expectedRevision: rev
            ),
            forbiddenSubstrings: forbidden
        )

        // 3. Symlinked intermediate directory and symlinked leaf inside a valid library must fail closed.
        let realLibrary = LibraryRecord(displayName: "RealLib", rootPath: realRoot.path)
        for symlinkPath in ["LinkedDir/Secret.md", "Docs/LinkedLeaf.md"] {
            let id = DocumentID(libraryID: realLibrary.id, relativePath: symlinkPath)
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(documentID: id, in: realLibrary, expectedRevision: rev),
                .unavailable(.symlinkNotAllowed)
            )
            assertUnavailableWithoutPathLeakage(
                DocumentReviewDiskVerifier.verifySync(documentID: id, in: realLibrary, expectedRevision: rev),
                forbiddenSubstrings: forbidden
            )
        }
    }
}
