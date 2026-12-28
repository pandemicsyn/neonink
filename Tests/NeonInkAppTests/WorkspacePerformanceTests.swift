import AppKit
@testable import NeonInk
@testable import NeonInkCore
import Synchronization
import XCTest

/// Opt in with NEONINK_BENCH_NOTES. Keep timing thresholds out of the regular test suite.
@MainActor
final class WorkspacePerformanceTests: XCTestCase {
    func testWorkspacePerformance() async throws {
        guard let value = ProcessInfo.processInfo.environment["NEONINK_BENCH_NOTES"] else {
            throw XCTSkip("Set NEONINK_BENCH_NOTES to run the workspace benchmark.")
        }
        let count = try XCTUnwrap(Int(value.trimmingCharacters(in: .whitespacesAndNewlines)))
        guard (10...50000).contains(count) else {
            return XCTFail("Use 10 to 50000 notes.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.resolvingSymlinksInPath().path)
        let groups = min(40, count)
        for group in 0..<groups {
            try FileManager.default.createDirectory(at: notes.appendingPathComponent("Area \(group)"), withIntermediateDirectories: true)
        }
        for index in 0..<count {
            let url = notes.appendingPathComponent("Area \(index % groups)/Note \(index).md")
            try Data("# Note \(index)\n".utf8).write(to: url)
        }

        let opens = Mutex(0)
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { _ in opens.withLock { $0 += 1 } })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("State/state.json")),
                             changeMonitor: monitor, autoLaunchRestore: false)
        addTeardownBlock { @MainActor in
            store.shutdownMonitoring()
            await monitor.shutdown()
            await store.lastSearchSyncTask?.value
            store.saveImmediately()
        }
        store.libraries = [library]
        let initial = try await monitor.startMonitoring(library).get()
        await store.applySuccessfulSnapshot(initial.snapshot, reconciliation: nil, isInitialBaseline: true)
        await store.lastSearchSyncTask?.value
        store.saveImmediately()
        XCTAssertEqual(store.documentsByLibrary[library.id]?.count, count)
        let path = "Area 0/Note 0.md"
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let file = notes.appendingPathComponent(path)
        var samples: [String: [Double]] = [:]
        func record(_ name: String, since start: ContinuousClock.Instant) {
            let elapsed = start.duration(to: .now).components
            samples[name, default: []].append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        for iteration in 0...5 {
            let queryStart = ContinuousClock.now
            let results = QuickOpenEngine.search(query: "note", libraries: [library],
                                                 documentsByLibrary: store.documentsByLibrary, scopeLibraryID: library.id)
            record("quickOpenQueryMs", since: queryStart)
            XCTAssertEqual(results.count, count)

            let data = Data("# Note 0\nRevision \(iteration)\n".utf8)
            try data.write(to: file, options: .atomic)
            opens.withLock { $0 = 0 }
            let scanStart = ContinuousClock.now
            let outcome = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: [path]).get()
            record("rescanMs", since: scanStart)
            samples["fileVisits", default: []].append(opens.withLock { Double($0) })
            XCTAssertEqual(outcome.snapshot.documents[id]?.revision, DocumentRevisionHasher.sha256Hex(data: data))
            XCTAssertEqual(outcome.reconciliation, LibraryReconciliation(libraryID: library.id, modified: [id]))
            let applyStart = ContinuousClock.now
            await store.applySuccessfulSnapshot(outcome.snapshot, reconciliation: outcome.reconciliation, isInitialBaseline: false)
            record("applySnapshotMs", since: applyStart)
            await store.lastSearchSyncTask?.value
            // An unchanged catalog would be fast too. Check that the edit arrived.
            let revision = DocumentRevisionHasher.sha256Hex(data: data)
            XCTAssertEqual(store.latestSnapshotsByLibrary[library.id]?.documents[id]?.revision, revision)
            let index = await store.searchCoordinator.currentIndex()
            let indexed = try await XCTUnwrap(index).indexedRevisions(for: library.id)
            XCTAssertEqual(indexed[path], revision)
            store.saveImmediately()
            XCTAssertEqual(store.documentsByLibrary[library.id]?.count, count)
        }
        await monitor.stopMonitoring(libraryID: library.id)

        let line = "Review the plan and read the latest notes before the meeting.   \n"
        let text = String(repeating: line, count: 2 * 1024 * 1024 / line.utf8.count)
        store.currentDocumentID = id
        store.loadedDocument = LoadedDocument(id: id, fileURL: file, format: .markdown, fileSizeBytes: Int64(text.utf8.count),
                                              sourceText: text, isTruncatedExcerpt: false, parsedDocument: nil, outline: [],
                                              fallbackReason: nil, parseDiagnostics: [])
        store.find.isPresented = true
        let expected = text.utf16.count / line.utf16.count * 3
        for _ in 0...5 {
            store.find.updateQuery("")
            let start = ContinuousClock.now
            store.find.updateQuery("the")
            record("findReturnMs", since: start)
            while store.find.matches.count != expected, start.duration(to: .now) < .seconds(10) {
                try await Task.sleep(for: .milliseconds(1))
            }
            record("findQueryMs", since: start)
            guard store.find.matches.count == expected else { return XCTFail("Find missed expected matches.") }
        }
        let matches = store.find.matches
        func reader() -> SelectableReaderView {
            SelectableReaderView(documentID: id, documentURL: file, renderedDocument: nil,
                                 sourceText: text, sourceRevision: store.loadedDocument?.contentRevision, documentFormat: .markdown,
                                 isSourceMode: true, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), findMatches: matches,
                                 activeFindMatchIndex: store.find.currentIndex, findRevision: store.find.revision, scrollTarget: nil,
                                 scrollRequestRevision: 0, onContentWidthChange: { _ in },
                                 onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        }
        let first = reader()
        let coordinator = first.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        defer { SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator) }
        scroll.frame = NSRect(x: 0, y: 0, width: 780, height: 700)
        scroll.layoutSubtreeIfNeeded()
        coordinator.applyViewUpdate(first)
        let textView = try XCTUnwrap(scroll.documentView as? NSTextView)
        let layout = try XCTUnwrap(textView.layoutManager)
        layout.ensureLayout(forBoundingRect: scroll.contentView.bounds, in: try XCTUnwrap(textView.textContainer))
        for index in 1...6 {
            store.find.next()
            XCTAssertEqual(store.find.currentIndex, index)
            let view = reader()
            let start = ContinuousClock.now
            coordinator.applyViewUpdate(view)
            record("findNextHighlightsMs", since: start)
        }
        let active = try XCTUnwrap(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: matches[6].location, effectiveRange: nil) as? NSColor)
        let passive = try XCTUnwrap(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: matches[5].location, effectiveRange: nil) as? NSColor)
        XCTAssertGreaterThan(active.alphaComponent, passive.alphaComponent)
        print("Workspace benchmark notes=\(count) matches=\(matches.count)")
        for name in samples.keys.sorted() {
            let values = try XCTUnwrap(samples[name]).dropFirst().sorted()
            print("Workspace \(name) median=\(values[values.count / 2]) samples=\(values)")
        }
    }
}
