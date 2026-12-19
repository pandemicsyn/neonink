import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class AppStoreMCPCanonicalPathReviewTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkAppMCPCanonicalPathTests") throws -> URL {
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

    private func isCaseSensitiveVolume(at root: URL) -> Bool {
        let values = try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames ?? false
    }

    private func makeStoreAndHandler(
        appSupportDir: URL,
        library: LibraryRecord
    ) throws -> (
        store: AppStore,
        persistence: PersistenceStore,
        reviewStore: ReviewInboxStore,
        handler: MCPLiveToolHandler
    ) {
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: [library],
                selectedSidebar: .library(library.id),
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )
        let accessStore = MCPAccessStore(stateURL: persistence.fileURL)
        try accessStore.setAccessLevel(.readWrite, for: library.id)

        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        let handler = MCPLiveToolHandler(stateURL: persistence.fileURL)
        return (store, persistence, reviewStore, handler)
    }

    private func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        return try await scanner.scanSnapshot(for: library).get()
    }

    // MARK: - Canonical Casing Integration (MCPLiveToolHandler + AppStore)

    func testNonCanonicalPathCasingDeduplicatesAndSurfacesInAppStoreInboxOnDrain() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPCanonicalCaseDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let planText = "# Migration Plan\n\nRollout details.\n"
        _ = try writeUTF8(planText, to: "Plans/Migration.md", in: libRoot)
        let planRev = sha256(planText)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let canonicalID = DocumentID(libraryID: library.id, relativePath: "Plans/Migration.md")
        let caseSensitive = isCaseSensitiveVolume(at: libRoot)

        let (store, persistence, _, handler) = try makeStoreAndHandler(
            appSupportDir: appSupport,
            library: library
        )
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // Submit using non-canonical lowercase casing on case-insensitive APFS.
        let firstInputPath = caseSensitive ? "Plans/Migration.md" : "plans/migration.md"
        let firstResponse = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: firstInputPath,
                expectedRevision: planRev
            )
        )
        XCTAssertEqual(firstResponse.path, "Plans/Migration.md")
        XCTAssertEqual(firstResponse.format, .markdown)
        XCTAssertEqual(firstResponse.revision, planRev)
        XCTAssertEqual(firstResponse.status, "pending")
        XCTAssertTrue(firstResponse.created)

        // Second submission with canonical casing must deduplicate (`created == false`).
        let secondResponse = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: "Plans/Migration.md",
                expectedRevision: planRev
            )
        )
        XCTAssertEqual(secondResponse.path, "Plans/Migration.md")
        XCTAssertFalse(secondResponse.created)

        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        let pendingBeforeDrain = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(pendingBeforeDrain.count, 1)
        XCTAssertEqual(pendingBeforeDrain[0].path, "Plans/Migration.md")

        // Drain queue into AppStore -> surfaces `Plans/Migration.md` cleanly and empties pending/.
        await store.drainMCPReviewQueue()

        let entry = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == canonicalID })
        XCTAssertEqual(entry.documentID.relativePath, "Plans/Migration.md")
        XCTAssertEqual(entry.changeKind, .reviewRequested)
        XCTAssertTrue(entry.isReviewRequested)
        XCTAssertTrue(entry.isUnread)
        XCTAssertTrue(entry.needsReview)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)

        // Re-submitting with non-canonical casing after drain remains deduplicated with zero pending entries.
        let thirdResponse = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: firstInputPath,
                expectedRevision: planRev
            )
        )
        XCTAssertEqual(thirdResponse.path, "Plans/Migration.md")
        XCTAssertFalse(thirdResponse.created)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }

    // MARK: - Unicode NFC/NFD Integration (MCPLiveToolHandler + AppStore)

    func testUnicodeNFCAndNFDVariantsDeduplicateAndSurfaceInAppStoreInbox() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPCanonicalUnicodeDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let nfdPath = "Plans/Cafe\u{0301}.md"
        let nfcPath = "Plans/Caf\u{00E9}.md"
        let cafeText = "# Cafe Rollout\n\nUnicode path test.\n"
        _ = try writeUTF8(cafeText, to: nfdPath, in: libRoot)
        let cafeRev = sha256(cafeText)

        let library = LibraryRecord(displayName: "UnicodeLib", rootPath: libRoot.path)
        let canonicalID = DocumentID(libraryID: library.id, relativePath: nfcPath)
        let caseSensitive = isCaseSensitiveVolume(at: libRoot)

        let (store, persistence, _, handler) = try makeStoreAndHandler(
            appSupportDir: appSupport,
            library: library
        )
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        let firstInput = caseSensitive ? nfdPath : "plans/cafe\u{0301}.md"
        let first = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: firstInput,
                expectedRevision: cafeRev
            )
        )
        XCTAssertTrue(first.created)
        XCTAssertEqual(Array(first.path.utf8), Array(nfcPath.utf8))

        let second = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: nfcPath,
                expectedRevision: cafeRev
            )
        )
        XCTAssertFalse(second.created)
        XCTAssertEqual(Array(second.path.utf8), Array(nfcPath.utf8))

        await store.drainMCPReviewQueue()

        let entry = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == canonicalID })
        XCTAssertEqual(entry.changeKind, .reviewRequested)
        XCTAssertTrue(entry.isUnread)
        XCTAssertTrue(entry.needsReview)

        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }

    // MARK: - Package Descendant Rejection (Zero Stranded Pending Entries)

    func testPackageDescendantReviewRequestRejectedWithZeroStrandedPendingEntries() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPPackageDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let normalText = "# Normal Doc\n"
        let bundleHTML = "<!doctype html><html><body><h1>Packaged Report</h1></body></html>"
        let customPkgHTML = "<!doctype html><html><body><h1>Finder Package</h1></body></html>"

        _ = try writeUTF8(normalText, to: "Docs/Normal.md", in: libRoot)
        _ = try writeUTF8(bundleHTML, to: "Sample.bundle/report.html", in: libRoot)
        _ = try writeUTF8(customPkgHTML, to: "CustomPkg/report.html", in: libRoot)
        try markAsPackageDirectory(libRoot.appendingPathComponent("CustomPkg", isDirectory: true))

        let library = LibraryRecord(displayName: "BundleLib", rootPath: libRoot.path)

        let (store, persistence, _, handler) = try makeStoreAndHandler(
            appSupportDir: appSupport,
            library: library
        )
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        XCTAssertEqual(store.documentsByLibrary[library.id]?.map(\.relativePath), ["Docs/Normal.md"])
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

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
                XCTFail("Expected package descendant \(path) to be rejected by requestReview.")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .invalidPath)
            }
        }

        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)

        await store.drainMCPReviewQueue()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }
}
