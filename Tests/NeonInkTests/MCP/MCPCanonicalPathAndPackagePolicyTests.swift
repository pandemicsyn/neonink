import Foundation
@testable import NeonInkCore
import NeonInkMCP
import XCTest

final class MCPCanonicalPathAndPackagePolicyTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkMCPCanonicalPathTests") throws -> URL {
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

    private func markAsPackageDirectory(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isPackage = true
        try mutableURL.setResourceValues(values)
    }

    private func isCaseSensitiveVolume(for library: LibraryRecord) throws -> Bool {
        let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library)
        defer { pinnedRoot.close() }
        return pinnedRoot.isCaseSensitiveVolume
    }

    private func makeSharedLibraryState(
        workspace: URL,
        library: LibraryRecord,
        accessLevel: MCPAccessLevel = .readWrite
    ) throws -> URL {
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let stateURL = appSupport.appendingPathComponent("state.json", isDirectory: false)
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(
                libraries: [library],
                selectedSidebar: .library(library.id),
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )
        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(accessLevel, for: library.id)
        return stateURL
    }

    // MARK: - Canonical On-Disk Paths (Case & Unicode Normalization)

    func testReadServiceReturnsCanonicalOnDiskPathForCaseAndUnicodeVariants() throws {
        let workspace = try makeTempDirectory(prefix: "MCPCanonicalReads")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let migrationText = """
        # Migration Plan

        ## Rollout

        Steps go here.
        """
        let nfdRelativePath = "Plans/Cafe\u{0301}.md"
        let nfcRelativePath = "Plans/Caf\u{00E9}.md"
        let cafeText = "# Cafe Notes\n\nEspresso.\n"
        let indexText = "# Index\n\nSee [Migration](../Plans/Migration.md).\n"

        _ = try writeUTF8(migrationText, to: "Plans/Migration.md", in: libRoot)
        _ = try writeUTF8(cafeText, to: nfdRelativePath, in: libRoot)
        _ = try writeUTF8(indexText, to: "Notes/Index.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let caseSensitive = try isCaseSensitiveVolume(for: library)

        // Exact-case & NFC/NFD canonicalization always returns NFC UTF-8 bytes.
        let nfcCanonicalFromNFD = try MCPReadService.canonicalPath(library: library, path: nfdRelativePath)
        let nfcCanonicalFromNFC = try MCPReadService.canonicalPath(library: library, path: nfcRelativePath)
        XCTAssertEqual(Array(nfcCanonicalFromNFD.utf8), Array(nfcRelativePath.utf8))
        XCTAssertEqual(Array(nfcCanonicalFromNFC.utf8), Array(nfcRelativePath.utf8))

        let cafeRawFromNFD = try MCPReadService.readRaw(library: library, path: nfdRelativePath)
        XCTAssertEqual(Array(cafeRawFromNFD.path.utf8), Array(nfcRelativePath.utf8))

        // On standard case-insensitive APFS, all read operations return the canonical on-disk casing.
        if !caseSensitive {
            let lowerPath = "plans/migration.md"
            XCTAssertEqual(
                try MCPReadService.canonicalPath(library: library, path: lowerPath),
                "Plans/Migration.md"
            )

            let raw = try MCPReadService.readRaw(library: library, path: lowerPath)
            XCTAssertEqual(raw.path, "Plans/Migration.md")
            XCTAssertEqual(raw.revision, sha256(migrationText))

            let doc = try MCPReadService.readDocument(library: library, path: lowerPath)
            XCTAssertEqual(doc.path, "Plans/Migration.md")
            XCTAssertEqual(doc.revision, raw.revision)

            let outline = try MCPReadService.outline(library: library, path: lowerPath)
            XCTAssertEqual(outline.path, "Plans/Migration.md")
            let rolloutSection = try XCTUnwrap(outline.sections.first { $0.title == "Rollout" })

            let section = try MCPReadService.readSection(
                library: library,
                path: lowerPath,
                sectionID: rolloutSection.sectionID
            )
            XCTAssertEqual(section.path, "Plans/Migration.md")

            let backlinks = try MCPReadService.backlinks(library: library, path: lowerPath)
            XCTAssertEqual(backlinks.path, "Plans/Migration.md")
            XCTAssertEqual(backlinks.backlinks.map(\.path), ["Notes/Index.md"])

            // Lowercase + NFD lookup resolves to exact on-disk casing + NFC UTF-8 bytes.
            let cafeLowerRaw = try MCPReadService.readRaw(library: library, path: "plans/cafe\u{0301}.md")
            XCTAssertEqual(Array(cafeLowerRaw.path.utf8), Array(nfcRelativePath.utf8))
        }
    }

    // MARK: - Review Request ID Normalization

    func testReviewRequestIDNormalizesUnicodeToNFC() {
        let libraryID = UUID()
        let revision = sha256("# Unicode Doc\n")
        let nfcPath = "Plans/Caf\u{00E9}.md"
        let nfdPath = "Plans/Cafe\u{0301}.md"

        XCTAssertNotEqual(Array(nfcPath.utf8), Array(nfdPath.utf8))

        let idFromNFC = MCPReviewRequest.makeRequestID(
            libraryID: libraryID,
            path: nfcPath,
            revision: revision
        )
        let idFromNFD = MCPReviewRequest.makeRequestID(
            libraryID: libraryID,
            path: nfdPath,
            revision: revision
        )
        XCTAssertEqual(idFromNFC, idFromNFD)
    }

    // MARK: - Consistent Package Descendant Rejection (Read, Write, Scan, Live Handler)

    func testPackageDescendantsRejectedConsistentlyAcrossScanReadWriteAndReview() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPPackagePolicy")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let visibleText = "# Visible\n\nSharedPackageToken\n"
        let bundleHTML = "<!doctype html><html><body><h1>Bundle Report</h1><p>SharedPackageToken</p></body></html>"
        let appMD = "# App Notes\n\n## Details\n\nSharedPackageToken\n"
        let customPkgHTML = "<!doctype html><html><body><h1>Custom Package</h1><p>SharedPackageToken</p></body></html>"

        _ = try writeUTF8(visibleText, to: "Docs/Visible.md", in: libRoot)
        _ = try writeUTF8(bundleHTML, to: "Sample.bundle/report.html", in: libRoot)
        _ = try writeUTF8(appMD, to: "Nested/App.app/notes.md", in: libRoot)
        _ = try writeUTF8(customPkgHTML, to: "CustomPkg/report.html", in: libRoot)
        try markAsPackageDirectory(libRoot.appendingPathComponent("CustomPkg", isDirectory: true))

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let stateURL = try makeSharedLibraryState(workspace: workspace, library: library)

        // 1. LibraryFileSystem.scanLibrary skips package descendants.
        let scanned = try LibraryFileSystem.scanLibrary(library).get()
        XCTAssertEqual(scanned.map(\.relativePath), ["Docs/Visible.md"])

        // 2. MCPReadService discovery and search skip package descendants.
        let listed = try MCPReadService.listDocuments(in: library)
        XCTAssertEqual(listed.documents.map(\.path), ["Docs/Visible.md"])

        let search = try MCPReadService.search(query: "SharedPackageToken", in: [library])
        XCTAssertEqual(search.hits.map(\.path), ["Docs/Visible.md"])

        // 3. Direct reads, outlines, backlinks, and canonicalPath reject package descendants.
        let packagePaths = [
            "Sample.bundle/report.html",
            "sample.bundle/report.html",
            "Nested/App.app/notes.md",
            "CustomPkg/report.html",
            "CustomPkg/missing.md"
        ]
        for path in packagePaths {
            XCTAssertThrowsError(try MCPReadService.read(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path), "read(\(path))")
            }
            XCTAssertThrowsError(try MCPReadService.readRaw(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path), "readRaw(\(path))")
            }
            XCTAssertThrowsError(try MCPReadService.canonicalPath(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path), "canonicalPath(\(path))")
            }
            XCTAssertThrowsError(try MCPReadService.outline(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path), "outline(\(path))")
            }
            XCTAssertThrowsError(try MCPReadService.backlinks(library: library, path: path)) { error in
                XCTAssertEqual(error as? MCPReadError, .excludedPath(path: path), "backlinks(\(path))")
            }
        }

        // 4. MCPWriteService (via MCPWritePathGuard) rejects creates and edits inside package directories
        // in both preview and commit modes, without creating any directories on disk.
        let writeCreatePaths = [
            "NewPackage.bundle/report.html",
            "Nested/Another.app/notes.md",
            "CustomPkg/new.html",
            "CustomPkg/sub/new.md"
        ]
        for path in writeCreatePaths {
            for preview in [true, false] {
                XCTAssertThrowsError(
                    try MCPWriteService.apply(
                        library: library,
                        path: path,
                        expectedRevision: nil,
                        content: path.hasSuffix(".html") ? "<html></html>" : "# New\n",
                        sectionID: nil,
                        preview: preview,
                        stateURL: stateURL,
                        resolveSection: { data, id in try MCPReadService.sectionRange(in: data, sectionID: id) },
                        reauthorize: { library }
                    )
                ) { error in
                    XCTAssertEqual(
                        error as? MCPWriteError,
                        .excludedPath(path: path),
                        "create(\(path), preview: \(preview))"
                    )
                }
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: libRoot.appendingPathComponent("NewPackage.bundle").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: libRoot.appendingPathComponent("Nested/Another.app").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: libRoot.appendingPathComponent("CustomPkg/new.html").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: libRoot.appendingPathComponent("CustomPkg/sub").path))

        // Replacing an existing HTML report inside a package directory is also rejected without modifying bytes.
        for (path, original) in [
            ("Sample.bundle/report.html", bundleHTML),
            ("CustomPkg/report.html", customPkgHTML)
        ] {
            for preview in [true, false] {
                XCTAssertThrowsError(
                    try MCPWriteService.apply(
                        library: library,
                        path: path,
                        expectedRevision: sha256(original),
                        content: "<html><body>Replaced</body></html>",
                        sectionID: nil,
                        preview: preview,
                        stateURL: stateURL,
                        resolveSection: { data, id in try MCPReadService.sectionRange(in: data, sectionID: id) },
                        reauthorize: { library }
                    )
                ) { error in
                    XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: path))
                }
            }
            let currentBytes = try String(contentsOf: libRoot.appendingPathComponent(path), encoding: .utf8)
            XCTAssertEqual(currentBytes, original)
        }

        // 5. MCPLiveToolHandler.requestReview rejects package descendants with zero stranded pending entries.
        let handler = MCPLiveToolHandler(stateURL: stateURL)
        let queue = MCPReviewQueue(stateURL: stateURL)

        for (path, content) in [
            ("Sample.bundle/report.html", bundleHTML),
            ("CustomPkg/report.html", customPkgHTML)
        ] {
            do {
                _ = try await handler.requestReview(
                    MCPRequestReviewRequest(
                        libraryID: library.id,
                        path: path,
                        expectedRevision: sha256(content)
                    )
                )
                XCTFail("Expected requestReview to reject package descendant \(path)")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .invalidPath)
            }
        }
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }

    func testLibraryRootItselfBeingAPackageStillAllowsTopLevelDocumentsButRejectsNestedPackages() throws {
        let workspace = try makeTempDirectory(prefix: "MCPPackageRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let bundleRoot = workspace.appendingPathComponent("NotesVault.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let topText = "# Top Level\n"
        _ = try writeUTF8(topText, to: "top.md", in: bundleRoot)
        _ = try writeUTF8("<html><body>Nested</body></html>", to: "Inner.bundle/report.html", in: bundleRoot)

        let library = LibraryRecord(displayName: "Vault", rootPath: bundleRoot.path)

        let scanned = try LibraryFileSystem.scanLibrary(library).get()
        XCTAssertEqual(scanned.map(\.relativePath), ["top.md"])

        let listed = try MCPReadService.listDocuments(in: library)
        XCTAssertEqual(listed.documents.map(\.path), ["top.md"])

        let raw = try MCPReadService.readRaw(library: library, path: "top.md")
        XCTAssertEqual(raw.path, "top.md")
        XCTAssertEqual(raw.revision, sha256(topText))

        XCTAssertThrowsError(try MCPReadService.readRaw(library: library, path: "Inner.bundle/report.html")) { error in
            XCTAssertEqual(error as? MCPReadError, .excludedPath(path: "Inner.bundle/report.html"))
        }
    }

    // MARK: - Live Handler Canonical Request Enqueue & Deduplication

    func testLiveToolHandlerRequestReviewCanonicalizesAndDeduplicatesCaseAndUnicodeVariants() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPLiveCanonicalReview")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let migrationText = "# Migration\n\nPlan.\n"
        let cafeText = "# Cafe\n\nMenu.\n"
        _ = try writeUTF8(migrationText, to: "Plans/Migration.md", in: libRoot)
        _ = try writeUTF8(cafeText, to: "Plans/Cafe\u{0301}.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let stateURL = try makeSharedLibraryState(workspace: workspace, library: library)
        let handler = MCPLiveToolHandler(stateURL: stateURL)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let caseSensitive = try isCaseSensitiveVolume(for: library)

        // 1. Unicode NFC vs NFD deduplication produces a single canonical NFC queue entry.
        let cafeRev = sha256(cafeText)
        let cafeNFC = "Plans/Caf\u{00E9}.md"
        let cafeFirst = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: "Plans/Cafe\u{0301}.md",
                expectedRevision: cafeRev
            )
        )
        XCTAssertTrue(cafeFirst.created)
        XCTAssertEqual(cafeFirst.status, "pending")
        XCTAssertEqual(Array(cafeFirst.path.utf8), Array(cafeNFC.utf8))

        let cafeSecond = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: cafeNFC,
                expectedRevision: cafeRev
            )
        )
        XCTAssertFalse(cafeSecond.created)
        XCTAssertEqual(Array(cafeSecond.path.utf8), Array(cafeNFC.utf8))

        // 2. Case-variant submission on case-insensitive APFS enqueues canonical path and deduplicates.
        let migrationRev = sha256(migrationText)
        let firstPath = caseSensitive ? "Plans/Migration.md" : "plans/migration.md"
        let firstResp = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: firstPath,
                expectedRevision: migrationRev
            )
        )
        XCTAssertTrue(firstResp.created)
        XCTAssertEqual(firstResp.status, "pending")
        XCTAssertEqual(firstResp.path, "Plans/Migration.md")

        let secondResp = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: "Plans/Migration.md",
                expectedRevision: migrationRev
            )
        )
        XCTAssertFalse(secondResp.created)
        XCTAssertEqual(secondResp.path, "Plans/Migration.md")

        let pending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(Set(pending.map(\.path)), Set(["Plans/Migration.md", cafeNFC]))
    }
}
