import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

private actor RecentlyChangedAsyncBuildGate {
    struct Request: Sendable {
        let index: Int
        let inputs: [RecentlyChangedLibraryInput]
    }

    private var requests: [Request] = []
    private var continuations: [Int: CheckedContinuation<RecentlyChangedSnapshot?, Never>] = [:]
    private var waiters: [(expectedCount: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func enqueue(inputs: [RecentlyChangedLibraryInput]) async -> RecentlyChangedSnapshot? {
        let requestIndex = requests.count
        requests.append(Request(index: requestIndex, inputs: inputs))
        notifyWaiters()
        return await withCheckedContinuation { continuation in
            continuations[requestIndex] = continuation
        }
    }

    func waitForRequestCount(_ count: Int) async {
        if requests.count >= count { return }
        await withCheckedContinuation { continuation in
            waiters.append((count, continuation))
        }
    }

    func requestCount() -> Int {
        requests.count
    }

    func inputs(at index: Int) -> [RecentlyChangedLibraryInput] {
        requests[index].inputs
    }

    func finish(index: Int, with snapshot: RecentlyChangedSnapshot?) {
        guard let continuation = continuations.removeValue(forKey: index) else { return }
        continuation.resume(returning: snapshot)
    }

    func finishBuilt(index: Int) {
        let built = RecentlyChangedPresentation.buildSnapshot(from: requests[index].inputs)
        finish(index: index, with: built)
    }

    private func notifyWaiters() {
        let currentCount = requests.count
        var remaining: [(expectedCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if currentCount >= waiter.expectedCount {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }
}

@MainActor
final class RecentlyChangedTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkRecentlyChangedTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(
        _ text: String,
        to relativePath: String,
        in root: URL,
        modifiedAt: Date? = nil
    ) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
        return url
    }

    private func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = []
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: .allLibraries,
                    currentDocument: nil,
                    appearance: .default,
                    libraryBaselines: [:]
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
    }

    private func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        return try await scanner.scanSnapshot(for: library).get()
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<4 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    // MARK: - 1. Pure Sorting, Deterministic Ties & Duplicate Filenames

    func testBuildItemsSortsNewestFirstAcrossLibrariesWithDeterministicTiesAndExcludesOffline() {
        let libAlpha = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            displayName: "Alpha",
            rootPath: "/tmp/alpha"
        )
        let libBeta = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            displayName: "Beta",
            rootPath: "/tmp/beta"
        )
        let libOffline = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            displayName: "OfflineLib",
            rootPath: "/tmp/offline"
        )

        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tMid = Date(timeIntervalSince1970: 1_700_000_500)
        let tNew = Date(timeIntervalSince1970: 1_700_001_000)

        let docNewHTML = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "reports/bench.html"),
            title: "Bench Report",
            fileName: "bench.html",
            relativePath: "reports/bench.html",
            directoryPath: "reports",
            format: .html,
            fileSize: 256,
            modifiedAt: tNew
        )
        let docTieBeta = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "README.md"),
            title: "Beta README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docTieAlphaB = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "docs/z.md"),
            title: "Alpha Z",
            fileName: "z.md",
            relativePath: "docs/z.md",
            directoryPath: "docs",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docTieAlphaA = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "README.md"),
            title: "Alpha README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docOld = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "archive.md"),
            title: "Archive",
            fileName: "archive.md",
            relativePath: "archive.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: tOld
        )
        let docNilDate = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "undated.md"),
            title: "Undated",
            fileName: "undated.md",
            relativePath: "undated.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: nil
        )
        let docOfflineNewest = DocumentItem(
            id: DocumentID(libraryID: libOffline.id, relativePath: "secret.md"),
            title: "Offline Doc",
            fileName: "secret.md",
            relativePath: "secret.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let built = RecentlyChangedPresentation.buildItems(
            libraries: [libBeta, libOffline, libAlpha],
            documentsByLibrary: [
                libAlpha.id: [docOld, docTieAlphaB, docTieAlphaA],
                libBeta.id: [docNilDate, docTieBeta, docNewHTML],
                libOffline.id: [docOfflineNewest]
            ],
            offlineLibraryIDs: [libOffline.id]
        )

        XCTAssertEqual(
            built.map(\.documentID),
            [
                docNewHTML.id,
                docTieAlphaB.id,
                docTieAlphaA.id,
                docTieBeta.id,
                docOld.id,
                docNilDate.id
            ],
            "Items must sort newest modifiedAt first, break ties by libraryName then case-insensitive relativePath (docs/z.md before README.md), put nil dates last, and omit offline libraries."
        )
        XCTAssertEqual(built.first?.format, .html)
        XCTAssertEqual(built.first?.libraryName, "Beta")
        XCTAssertEqual(built.first?.relativePath, "reports/bench.html")

        let duplicates = RecentlyChangedPresentation.duplicateFileNames(in: built)
        XCTAssertEqual(duplicates, ["readme.md"])

        let snapshot = RecentlyChangedPresentation.buildSnapshot(
            libraries: [libBeta, libOffline, libAlpha],
            documentsByLibrary: [
                libAlpha.id: [docOld, docTieAlphaB, docTieAlphaA],
                libBeta.id: [docNilDate, docTieBeta, docNewHTML],
                libOffline.id: [docOfflineNewest]
            ],
            offlineLibraryIDs: [libOffline.id]
        )
        let options = [
            SearchLibraryOption(library: libAlpha, isOffline: false),
            SearchLibraryOption(library: libBeta, isOffline: false),
            SearchLibraryOption(library: libOffline, isOffline: true)
        ]
        XCTAssertEqual(snapshot.allItems, built)
        XCTAssertEqual(snapshot.allDuplicateFileNames, ["readme.md"])
        XCTAssertEqual(
            snapshot.items(for: .library(libAlpha.id), availableLibraries: options).map(\.documentID),
            [docTieAlphaB.id, docTieAlphaA.id, docOld.id]
        )
        XCTAssertEqual(
            snapshot.items(for: .library(libBeta.id), availableLibraries: options).map(\.documentID),
            [docNewHTML.id, docTieBeta.id, docNilDate.id]
        )
        XCTAssertTrue(snapshot.duplicateFileNames(for: .library(libAlpha.id), availableLibraries: options).isEmpty)
        XCTAssertTrue(snapshot.items(for: .library(libOffline.id), availableLibraries: options).isEmpty)
    }

    func testDeterministicTieBreakByLibraryUUIDWhenLibraryNamesAndPathsMatch() {
        let lowID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let highID = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let lib1 = LibraryRecord(id: lowID, displayName: "Notes", rootPath: "/tmp/notes1")
        let lib2 = LibraryRecord(id: highID, displayName: "Notes", rootPath: "/tmp/notes2")
        let sameDate = Date(timeIntervalSince1970: 1_700_000_000)

        let item1 = DocumentItem(
            id: DocumentID(libraryID: lowID, relativePath: "README.md"),
            title: "README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 10,
            modifiedAt: sameDate
        )
        let item2 = DocumentItem(
            id: DocumentID(libraryID: highID, relativePath: "README.md"),
            title: "README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 10,
            modifiedAt: sameDate
        )

        let orderA = RecentlyChangedPresentation.buildItems(
            libraries: [lib2, lib1],
            documentsByLibrary: [lowID: [item1], highID: [item2]],
            offlineLibraryIDs: []
        )
        let orderB = RecentlyChangedPresentation.buildItems(
            libraries: [lib1, lib2],
            documentsByLibrary: [highID: [item2], lowID: [item1]],
            offlineLibraryIDs: []
        )

        XCTAssertEqual(orderA.map(\.documentID), [item1.id, item2.id])
        XCTAssertEqual(orderA, orderB)
    }

    // MARK: - 2. Empty States & Timestamp Formatting

    func testChangesSinceReadingDoesNotHideReconnectAddLibraryOrProgress() {
        let connected = SearchLibraryOption(id: UUID(), displayName: "Notes", isOffline: false)
        let offline = SearchLibraryOption(id: UUID(), displayName: "Archive", isOffline: true)
        func state(_ libraries: [SearchLibraryOption], scope: FullTextSearchScope = .allLibraries,
                   scanning: Set<UUID> = [], loading: Bool = false) -> RecentlyChangedEmptyStateKind? {
            RecentlyChangedPresentation.emptyState(
                libraries: libraries, scope: scope, visibleItems: [], scanningLibraryIDs: scanning,
                isLoading: loading, showOnlyChangesSinceReading: true
            )
        }

        XCTAssertEqual(state([]), .noLibraries)
        XCTAssertEqual(state([offline]), .allLibrariesOffline)
        XCTAssertEqual(state([connected, offline], scope: .library(offline.id)),
                       .scopedLibraryOffline(libraryID: offline.id, libraryName: "Archive", hasOtherConnectedLibraries: true))
        for scope in [FullTextSearchScope.allLibraries, .library(connected.id)] {
            XCTAssertEqual(state([connected], scope: scope, scanning: [connected.id]), .scanning)
            XCTAssertEqual(state([connected], scope: scope, loading: true), .loading)
            XCTAssertEqual(state([connected], scope: scope), .noNewChanges)
        }
    }

    func testEmptyStatesCoverNoLibrariesScanningOfflineAndEmptyScope() {
        let libA = SearchLibraryOption(id: UUID(), displayName: "Notes", isOffline: false)
        let libB = SearchLibraryOption(id: UUID(), displayName: "Docs", isOffline: true)

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .noLibraries
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libB.id),
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .scopedLibraryOffline(libraryID: libB.id, libraryName: "Docs", hasOtherConnectedLibraries: true)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .allLibrariesOffline
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [libA.id]
            ),
            .scanning
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libA.id),
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .noDocuments(scopedLibraryName: "Notes", canBroadenToAllLibraries: false)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .loading
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libA.id),
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .loading
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libB.id),
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .scopedLibraryOffline(libraryID: libB.id, libraryName: "Docs", hasOtherConnectedLibraries: true)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .allLibrariesOffline
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .noLibraries
        )

        let sampleItem = RecentlyChangedRowItem(
            documentID: DocumentID(libraryID: libA.id, relativePath: "README.md"),
            title: "README",
            libraryName: "Notes",
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertNil(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [sampleItem],
                scanningLibraryIDs: [],
                isLoading: true
            )
        )
    }

    func testTimestampFormattingIsDeterministicAcrossRanges() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_US_POSIX")
        let reference = utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 18, minute: 0, second: 0))!

        XCTAssertNil(
            RecentlyChangedPresentation.formattedTimestamp(for: nil, relativeTo: reference, calendar: utcCalendar, locale: locale)
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: reference.addingTimeInterval(-30),
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "Just now"
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: reference.addingTimeInterval(-15 * 60),
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "15m ago"
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: reference.addingTimeInterval(-4 * 3600),
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "4h ago"
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10, minute: 0))!,
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "Yesterday"
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: utcCalendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 10, minute: 0))!,
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "Nov 5"
        )
        XCTAssertEqual(
            RecentlyChangedPresentation.formattedTimestamp(
                for: utcCalendar.date(from: DateComponents(year: 2025, month: 7, day: 4, hour: 10, minute: 0))!,
                relativeTo: reference,
                calendar: utcCalendar,
                locale: locale
            ),
            "Jul 4, 2025"
        )
    }

    // MARK: - 3. AppStore Integration: Caching, Scope Switching, Pane Preservation, Offline & Removal

    func testAppStoreRecentlyChangedCachesSortAcrossScopesPreservesPaneAndHandlesOfflineRemoval() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Old Note\n\nEarlier note.\n", to: "README.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("<!doctype html><html><body><h1>Benchmark</h1></body></html>", to: "reports/bench.html", in: rootB, modifiedAt: t2)
        _ = try writeUTF8("# Latest Plan\n\nNewest changes.\n", to: "README.md", in: rootB, modifiedAt: t3)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "README.md")
        let docBReport = DocumentID(libraryID: libB.id, relativePath: "reports/bench.html")
        let docBLatest = DocumentID(libraryID: libB.id, relativePath: "README.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Baseline scan while Recently Changed is hidden must not sort or populate Inbox.
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 0)

        // Switching to Recently Changed builds once, then scope switches filter cached snapshot without re-sorting.
        store.selectRecentlyChanged()
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        XCTAssertTrue(store.isRecentlyChangedSelected)
        XCTAssertEqual(
            store.visibleRecentlyChangedItems.map(\.documentID),
            [docBLatest, docBReport, docA]
        )
        XCTAssertEqual(store.recentlyChangedDuplicateFileNames, ["readme.md"])

        let rebuildCountAfterOpen = store.recentlyChangedRebuildCount
        XCTAssertEqual(rebuildCountAfterOpen, 1)

        store.updateRecentlyChangedScope(.library(libB.id))
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docBLatest, docBReport])
        XCTAssertTrue(store.recentlyChangedDuplicateFileNames.isEmpty)
        XCTAssertEqual(store.recentlyChangedRebuildCount, rebuildCountAfterOpen, "Scope switch must filter without re-sorting.")

        store.updateRecentlyChangedScope(.allLibraries)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docBLatest, docBReport, docA])
        XCTAssertEqual(store.recentlyChangedRebuildCount, rebuildCountAfterOpen, "Returning to All Libraries must not re-sort.")

        // Selecting a row opens reader normally and preserves the Recently Changed pane.
        let firstItem = try XCTUnwrap(store.visibleRecentlyChangedItems.first)
        store.openRecentlyChangedItem(firstItem)
        await flushDocumentWork(store)

        XCTAssertEqual(store.middlePane, .recentlyChanged, "Opening a Recently Changed row must preserve the selected pane.")
        XCTAssertEqual(store.currentDocumentID, docBLatest)
        XCTAssertEqual(store.loadedDocument?.id, docBLatest)

        // Next Document navigation stays inside Recently Changed order and preserves the pane.
        store.selectAdjacentDocument(offset: 1)
        await flushDocumentWork(store)
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        XCTAssertEqual(store.currentDocumentID, docBReport)

        // Renaming a library updates library context in Recently Changed rows.
        store.renameLibrary(id: libA.id, to: "Personal Notes")
        XCTAssertEqual(
            store.visibleRecentlyChangedItems.first(where: { $0.documentID == docA })?.libraryName,
            "Personal Notes"
        )

        // Going offline removes that library's rows immediately from Recently Changed.
        store.offlineLibraryIDs.insert(libB.id)
        store.rebuildRecentlyChangedItems()
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])

        // Re-applying snapshot brings it back online cleanly.
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: false)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docBLatest, docBReport, docA])

        // Removing a scoped library resets scope to All Libraries and drops its rows.
        store.updateRecentlyChangedScope(.library(libB.id))
        store.removeLibrary(id: libB.id)
        XCTAssertEqual(store.recentlyChangedScope, .allLibraries)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        await store.lastRemoveLibraryTask?.value

        // User library folders remain strictly read-only.
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    // MARK: - 4. Lazy Invalidation, Off-Main Async Refresh, Burst Coalescing & Stale-Result Protection

    func testInactivePaneInvalidatesLazilyWithoutSortingUntilVisibleAndCachesAcrossToggles() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedInactive")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)

        // All startup scans, renames, offline transitions and scope changes while hidden do zero sorting.
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)
        store.renameLibrary(id: libA.id, to: "Personal Notes")
        store.offlineLibraryIDs.insert(libB.id)
        store.rebuildRecentlyChangedItems()
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: false)
        store.updateRecentlyChangedScope(.library(libA.id))
        store.updateRecentlyChangedScope(.allLibraries)

        XCTAssertEqual(store.middlePane, .documents)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 0)
        XCTAssertNil(store.recentlyChangedRefreshTask)
        XCTAssertFalse(store.isLoadingRecentlyChanged)

        // Becoming visible sorts once with all accumulated state.
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentlyChangedRebuildCount, 1)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docB, docA])
        XCTAssertEqual(
            store.visibleRecentlyChangedItems.first(where: { $0.documentID == docA })?.libraryName,
            "Personal Notes"
        )

        // Hiding and re-showing without invalidation reuses cache without re-sorting.
        store.middlePane = .documents
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentlyChangedRebuildCount, 1)

        // Updating while hidden invalidates lazily without sorting until reopened.
        store.middlePane = .documents
        _ = try writeUTF8("# Note A Updated\n", to: "a.md", in: rootA, modifiedAt: t3)
        let updatedSnapA = try await scanSnapshot(for: libA)
        await store.applySuccessfulSnapshot(updatedSnapA, reconciliation: nil, isInitialBaseline: false)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 1)

        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentlyChangedRebuildCount, 2)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA, docB])
    }

    func testActiveLargeListRefreshesOffMainShowsLoadingWithoutEmptyFlashAndPreservesScopeChangeDuringLoad() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedAsyncRefresh")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Alpha\n", to: "README.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Beta 1\n", to: "guide.md", in: rootB, modifiedAt: t2)
        _ = try writeUTF8("# Beta 2\n", to: "README.md", in: rootB, modifiedAt: t3)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "README.md")
        let docBGuide = DocumentID(libraryID: libB.id, relativePath: "guide.md")
        let docBReadme = DocumentID(libraryID: libB.id, relativePath: "README.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        store.recentlyChangedSyncBuildThreshold = 0
        store.recentlyChangedBurstCoalesceDuration = .zero
        store.recentlyChangedAsyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        let initialRequests = await gate.requestCount()
        XCTAssertEqual(initialRequests, 0)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 0)

        // Opening Recently Changed synchronously enters loading state so UI never flashes `.noDocuments`.
        store.selectRecentlyChanged()
        XCTAssertTrue(store.isLoadingRecentlyChanged)
        XCTAssertTrue(store.visibleRecentlyChangedItems.isEmpty)
        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: store.searchLibraryOptions,
                scope: store.recentlyChangedScope,
                visibleItems: store.visibleRecentlyChangedItems,
                scanningLibraryIDs: store.scanningLibraryIDs,
                isLoading: store.isLoadingRecentlyChanged
            ),
            .loading
        )

        await gate.waitForRequestCount(1)

        // User narrows scope while the initial off-main sort is still running.
        store.updateRecentlyChangedScope(.library(libB.id))

        await gate.finishBuilt(index: 0)
        await store.recentlyChangedRefreshTask?.value

        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 1)
        XCTAssertEqual(store.recentlyChangedScope, .library(libB.id))
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docBReadme, docBGuide])
        XCTAssertTrue(store.recentlyChangedDuplicateFileNames.isEmpty)

        // Broadening back to All Libraries uses the cached snapshot with zero re-sorting.
        store.updateRecentlyChangedScope(.allLibraries)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docBReadme, docBGuide, docA])
        XCTAssertEqual(store.recentlyChangedDuplicateFileNames, ["readme.md"])
        XCTAssertEqual(store.recentlyChangedRebuildCount, 1)

        // Default Task.detached off-main path also completes cleanly.
        store.recentlyChangedAsyncBuilder = nil
        store.renameLibrary(id: libA.id, to: "Field Notes")
        XCTAssertTrue(store.isLoadingRecentlyChanged)
        await store.recentlyChangedRefreshTask?.value
        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(store.recentlyChangedRebuildCount, 2)
        XCTAssertEqual(
            store.visibleRecentlyChangedItems.first(where: { $0.documentID == docA })?.libraryName,
            "Field Notes"
        )
    }

    func testActiveBurstCoalescesAndLateSupersededRefreshNeverOverwritesCurrentResultsOrScope() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedBurstAndLate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        store.recentlyChangedSyncBuildThreshold = 0
        store.recentlyChangedBurstCoalesceDuration = .milliseconds(20)
        store.recentlyChangedAsyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Initial load (request 0).
        store.selectRecentlyChanged()
        await gate.waitForRequestCount(1)
        await gate.finishBuilt(index: 0)
        await store.recentlyChangedRefreshTask?.value
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docB, docA])

        // Rapid synchronous burst of 3 mutations coalesces into a single off-main build (request 1).
        store.renameLibrary(id: libA.id, to: "Notes v1")
        store.renameLibrary(id: libA.id, to: "Notes v2")
        store.renameLibrary(id: libA.id, to: "Notes v3")
        await gate.waitForRequestCount(2)

        let countAfterBurst = await gate.requestCount()
        XCTAssertEqual(countAfterBurst, 2, "Burst mutations must coalesce into one refresh instead of building intermediate states.")
        let burstInputs = await gate.inputs(at: 1)
        XCTAssertEqual(burstInputs.first(where: { $0.libraryID == libA.id })?.displayName, "Notes v3")

        // Keep request 1 paused and supersede it with a newer snapshot + scope switch (request 2).
        let supersededTask = store.recentlyChangedRefreshTask
        store.recentlyChangedBurstCoalesceDuration = .zero
        _ = try writeUTF8("# Note A Latest\n", to: "a.md", in: rootA, modifiedAt: t3)
        let snapALatest = try await scanSnapshot(for: libA)
        await store.applySuccessfulSnapshot(snapALatest, reconciliation: nil, isInitialBaseline: false)
        await gate.waitForRequestCount(3)

        store.updateRecentlyChangedScope(.library(libA.id))

        // Finish the newer request 2 first.
        await gate.finishBuilt(index: 2)
        await store.recentlyChangedRefreshTask?.value

        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(store.recentlyChangedScope, .library(libA.id))
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])
        let rebuildCountAfterLatest = store.recentlyChangedRebuildCount

        // Deliver superseded request 1 late — must not replace current scope or results.
        let staleSnapshot = RecentlyChangedPresentation.buildSnapshot(from: burstInputs)
        await gate.finish(index: 1, with: staleSnapshot)
        await supersededTask?.value

        XCTAssertEqual(store.recentlyChangedScope, .library(libA.id))
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])
        XCTAssertEqual(store.recentlyChangedItems.map(\.documentID), [docA, docB])
        XCTAssertEqual(store.recentlyChangedRebuildCount, rebuildCountAfterLatest)
        XCTAssertFalse(store.isLoadingRecentlyChanged)
    }

    func testLateResultAfterLibraryRemovedOfflineOrPaneHiddenNeverSurfacesStaleEntries() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedRemoveOfflineHidden")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        store.recentlyChangedSyncBuildThreshold = 0
        store.recentlyChangedBurstCoalesceDuration = .zero
        store.recentlyChangedAsyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Initial load (request 0).
        store.selectRecentlyChanged()
        await gate.waitForRequestCount(1)
        await gate.finishBuilt(index: 0)
        await store.recentlyChangedRefreshTask?.value

        // A. Remove scoped library while an async refresh containing it (request 1) is in flight.
        store.updateRecentlyChangedScope(.library(libB.id))
        store.renameLibrary(id: libB.id, to: "Project Renamed")
        await gate.waitForRequestCount(2)
        let staleRemoveTask = store.recentlyChangedRefreshTask

        store.removeLibrary(id: libB.id)
        XCTAssertEqual(store.recentlyChangedScope, .allLibraries)
        XCTAssertFalse(store.visibleRecentlyChangedItems.contains { $0.documentID.libraryID == libB.id })
        XCTAssertTrue(store.isLoadingRecentlyChanged)

        // Replacement refresh for remaining libA starts (request 2).
        await gate.waitForRequestCount(3)

        // Late delivery of request 1 (containing removed libB) must not surface libB or clear loading.
        await gate.finishBuilt(index: 1)
        await staleRemoveTask?.value
        XCTAssertTrue(store.isLoadingRecentlyChanged)
        XCTAssertFalse(store.visibleRecentlyChangedItems.contains { $0.documentID.libraryID == libB.id })

        // Finishing request 2 publishes only libA.
        await gate.finishBuilt(index: 2)
        await store.recentlyChangedRefreshTask?.value
        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])
        await store.lastRemoveLibraryTask?.value

        // B. Library goes offline while an async refresh (request 3) is in flight.
        store.renameLibrary(id: libA.id, to: "Notes Online")
        await gate.waitForRequestCount(4)
        let staleOfflineTask = store.recentlyChangedRefreshTask

        store.offlineLibraryIDs.insert(libA.id)
        store.rebuildRecentlyChangedItems()
        XCTAssertTrue(store.visibleRecentlyChangedItems.isEmpty)
        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: store.searchLibraryOptions,
                scope: store.recentlyChangedScope,
                visibleItems: store.visibleRecentlyChangedItems,
                scanningLibraryIDs: store.scanningLibraryIDs,
                isLoading: store.isLoadingRecentlyChanged
            ),
            .allLibrariesOffline
        )

        // Late delivery of request 3 must never resurrect the offline library.
        await gate.finishBuilt(index: 3)
        await staleOfflineTask?.value
        XCTAssertTrue(store.visibleRecentlyChangedItems.isEmpty)
        XCTAssertFalse(store.isLoadingRecentlyChanged)

        // C. Pane hidden while an async refresh (request 4) is in flight cancels and preserves dirty state.
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: false)
        await gate.waitForRequestCount(5)
        let hiddenTask = store.recentlyChangedRefreshTask
        let rebuildCountBeforeHide = store.recentlyChangedRebuildCount

        store.middlePane = .documents
        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertNil(store.recentlyChangedRefreshTask)

        await gate.finishBuilt(index: 4)
        await hiddenTask?.value
        XCTAssertEqual(store.recentlyChangedRebuildCount, rebuildCountBeforeHide)

        // Reopening Recently Changed schedules a fresh build (request 5) because dirty state was preserved.
        store.selectRecentlyChanged()
        XCTAssertTrue(store.isLoadingRecentlyChanged)
        await gate.waitForRequestCount(6)
        await gate.finishBuilt(index: 5)
        await store.recentlyChangedRefreshTask?.value

        XCTAssertFalse(store.isLoadingRecentlyChanged)
        XCTAssertEqual(store.visibleRecentlyChangedItems.map(\.documentID), [docA])
    }
}
