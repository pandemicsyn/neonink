import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import NeonInkMCP
@testable import NeonInkRendering
import SwiftUI
import Synchronization
import WebKit
import XCTest

// MARK: - Free Shared Helpers

nonisolated func pauseSave(
    entered: XCTestExpectation,
    until release: DispatchSemaphore,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    entered.fulfill()
    // Outlast the callers' bounded waits so an expired gate is a test failure.
    XCTAssertEqual(release.wait(timeout: .now() + 60), .success, "The test never released the save.", file: file, line: line)
}

nonisolated func captureAnchor(
    in text: String,
    quote: String,
    surface: AnchorSurfaceKind,
    revision: String,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> TextQuoteAnchor {
    let nsRange = (text as NSString).range(of: quote)
    XCTAssertNotEqual(nsRange.location, NSNotFound, "Quote not found: \(quote)", file: file, line: line)
    return try XCTUnwrap(
        TextQuoteAnchor.capture(in: text, range: nsRange, surface: surface, revision: revision),
        "Failed to capture TextQuoteAnchor for quote: \(quote)",
        file: file,
        line: line
    )
}

nonisolated func assertNoMetadataLeaked(
    inside roots: [URL],
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let forbiddenTopLevel = ["MCP", "Review", "Annotations", "RevisionReview", "Drafts", "state.json"]
    // A prefix also covers the -wal, -shm and -journal files beside a database.
    let forbiddenDatabases = ["search.sqlite", "positions.sqlite", "checkpoints.sqlite"]
    for root in roots {
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        for name in forbiddenTopLevel {
            XCTAssertFalse(entries.contains(name), "Metadata '\(name)' leaked into \(root.path)", file: file, line: line)
        }
        for name in entries where forbiddenDatabases.contains(where: { name.hasPrefix($0) }) {
            XCTFail("Metadata '\(name)' leaked into \(root.path)", file: file, line: line)
        }
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let relPath = enumerator?.nextObject() as? String {
            let leaf = (relPath as NSString).lastPathComponent
            XCTAssertFalse(
                leaf.hasPrefix(".neonink-tmp-"),
                "Temporary file leaked into \(root.path): \(relPath)",
                file: file,
                line: line
            )
        }
    }
}

/// Lets work already queued on the main dispatch queue run first.
@MainActor
func mainQueueTurn() async {
    await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
}

nonisolated func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
    let scanner = LibrarySnapshotScanner()
    return try await scanner.scanSnapshot(for: library).get()
}

// MARK: - Shared Editor Views

@MainActor
var lightTheme: ResolvedThemeSnapshot {
    AppearancePreferences.default.snapshot(for: .light)
}

@MainActor
var darkTheme: ResolvedThemeSnapshot {
    AppearancePreferences.default.snapshot(for: .dark)
}

@MainActor
func sourceView(_ view: NSView) -> MarkdownSourceTextView? {
    if let editor = view as? MarkdownSourceTextView { return editor }
    for item in view.subviews {
        if let editor = sourceView(item) { return editor }
    }
    return nil
}

@MainActor
func findSourceTextViews(in root: NSView) -> [MarkdownSourceTextView] {
    var found: [MarkdownSourceTextView] = []
    if let textView = root as? MarkdownSourceTextView {
        found.append(textView)
    }
    for subview in root.subviews {
        found.append(contentsOf: findSourceTextViews(in: subview))
    }
    return found
}

// MARK: - Shared XCTestCase Helpers

extension XCTestCase {
    /// Models a real AppKit event boundary by completing one pass of the default run-loop mode so
    /// `UndoManager`'s `groupsByEvent` observer closes the active implicit event group cleanly.
    @MainActor
    func finishEventTurn() {
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    nonisolated func makeTempDirectory(prefix: String = "NeonInkAppTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    nonisolated func writeData(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    @discardableResult
    nonisolated func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        try writeData(Data(text.utf8), to: relativePath, in: root)
    }

    nonisolated func sha256(_ text: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
    }

    /// Every entry below root. Directories end in "/" and symbolic links store their
    /// destination, so an added empty folder or a changed link also differs.
    nonisolated func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        var failure: (any Error)?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: []) { _, error in
            failure = error
            return false
        }
        let enumerator = try XCTUnwrap(contents)
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: keys)
            // The enumerator may return a /private/var URL for a /var root.
            let relative = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            if values.isSymbolicLink == true {
                result[relative + "@"] = try Data(FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)
            } else if values.isDirectory == true {
                result[relative + "/"] = Data()
            } else if values.isRegularFile == true {
                result[relative] = try Data(contentsOf: url)
            }
        }
        if let failure { throw failure }
        return result
    }

    /// PersistenceStore.load returns an empty registry for a missing or damaged file. This throws instead.
    nonisolated func savedRegistry(
        _ persistence: PersistenceStore, file: StaticString = #filePath, line: UInt = #line
    ) throws -> AppStateSnapshot {
        let result = persistence.loadResult()
        guard case .loaded(let registry) = result else {
            XCTFail("Expected a saved library list, got \(result)", file: file, line: line)
            throw CocoaError(.fileReadCorruptFile)
        }
        return registry
    }

    /// Unlike a nil loadDraft, this fails for a damaged or unreadable recovery copy.
    @MainActor
    func assertDraftMissing(
        _ id: DocumentID, in drafts: EditorDraftStore, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let result = await drafts.loadResult(for: id)
        XCTAssertEqual(result, .missing, "Recovery copy for \(id.relativePath)", file: file, line: line)
    }

    @MainActor
    func firstSubview<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = firstSubview(of: type, in: child) { return found }
        }
        return nil
    }

    @MainActor
    func flushDocumentWork(_ store: AppStore) async {
        // Loop because loadTask schedules renderTask and renderTask schedules markReadTask.
        for _ in 0..<6 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil
                || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    /// Opens a note as the app does, relying on the store to tell the editor about the load.
    @MainActor
    func openFromStore(_ docID: DocumentID, in store: AppStore) async {
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
    }

    @MainActor
    func openAndLoad(_ docID: DocumentID, in store: AppStore) async {
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        store.sourceEditor.documentDidLoad()
    }

    @MainActor
    func reconcileLibrary(
        _ library: LibraryRecord,
        into store: AppStore,
        previousSnapshot: LibrarySnapshot? = nil
    ) async throws -> LibrarySnapshot {
        let snapshot = try await scanSnapshot(for: library)
        let reconciliation = previousSnapshot.map {
            LibraryReconciler.reconcile(previous: $0, current: snapshot)
        }
        await store.applySuccessfulSnapshot(
            snapshot,
            reconciliation: reconciliation,
            isInitialBaseline: previousSnapshot == nil
        )
        return snapshot
    }

    /// Reconciles against the store's published snapshot, or publishes a first one.
    @MainActor
    func scan(_ store: AppStore, _ library: LibraryRecord) async throws {
        let scanner = LibrarySnapshotScanner()
        if let previous = store.latestSnapshotsByLibrary[library.id] {
            let result = try await scanner.scanAndReconcile(library, against: previous).get()
            await store.applySuccessfulSnapshot(result.snapshot, reconciliation: result.reconciliation, isInitialBaseline: false)
        } else {
            let snapshot = try await scanner.scanSnapshot(for: library).get()
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        }
    }

    /// A text field passes Return to the default button through the app's
    /// current event, so take the key from the queue like the app does.
    @MainActor
    func pressReturnToSave(in sheet: NSWindow) throws {
        try NSApp.postEvent(XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )), atStart: true)
        try sheet.sendEvent(XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: .now, inMode: .default, dequeue: true)))
    }

    /// Waits for a task that a regression could leave behind a held gate. Release the gate when this returns false.
    @MainActor
    func finishes(_ task: Task<Void, Never>, within seconds: TimeInterval = 5) async -> Bool {
        let done = XCTestExpectation(description: "The task finished")
        Task {
            await task.value
            done.fulfill()
        }
        return await XCTWaiter.fulfillment(of: [done], timeout: seconds) == .completed
    }

    /// Lookups suspended until a move ends. The barrier is private, so read it by name. A rename fails the unwrap.
    @MainActor
    func lookupsWaitingForMove(in store: AppStore, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let moves = try XCTUnwrap(Mirror(reflecting: store.readingPositions).descendant("moves"), file: file, line: line)
        return try Mirror(reflecting: moves).children.reduce(0) { count, entry in
            let state = try XCTUnwrap(Mirror(reflecting: entry.value).children.first { $0.label == "value" }, file: file, line: line)
            let readers = Mirror(reflecting: state.value).descendant("readers") as? [CheckedContinuation<Void, Never>]
            return try count + XCTUnwrap(readers, file: file, line: line).count
        }
    }

    /// Opens a note while a move holds its reading position and returns its load once the lookup is waiting.
    @MainActor
    func openBlockedByMove(
        _ id: DocumentID, in store: AppStore, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> Task<Void, Never> {
        let waiting = try lookupsWaitingForMove(in: store, file: file, line: line)
        store.openDocument(id, recordHistory: false, userInitiated: false)
        let load = try XCTUnwrap(store.loadTask, file: file, line: line)
        let deadline = ContinuousClock.now + .seconds(5)
        while try lookupsWaitingForMove(in: store, file: file, line: line) == waiting {
            guard ContinuousClock.now < deadline else {
                XCTFail("The lookup never reached the move.", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.currentDocumentID, id, file: file, line: line)
        return load
    }

    @MainActor
    func shutdownAppStore(_ store: AppStore) async {
        store.saveImmediately()
        store.shutdownMonitoring()
        await store.changeMonitor.shutdown()
    }

    @MainActor
    func startEmbeddedService(
        for store: AppStore
    ) async throws -> (service: MCPHTTPService, client: LoopbackMCPClient, token: String) {
        let token = LoopbackMCPClient.makeBearerToken()
        XCTAssertGreaterThanOrEqual(token.utf8.count, 32)
        let service = MCPHTTPService(handler: store.makeMCPToolHandler(), token: token)
        let port = try await service.start(port: 0)
        XCTAssertGreaterThan(port, 0)
        return (service, LoopbackMCPClient(port: port, token: token), token)
    }

    @MainActor
    func withEmbeddedService<T>(
        for store: AppStore,
        body: @MainActor (MCPHTTPService, LoopbackMCPClient, String) async throws -> T
    ) async throws -> T {
        let (service, client, token) = try await startEmbeddedService(for: store)
        do {
            let result = try await body(service, client, token)
            client.invalidate()
            await service.stop()
            return result
        } catch {
            client.invalidate()
            await service.stop()
            throw error
        }
    }

    @MainActor
    func waitFor(
        _ condition: () -> Bool,
        message: String = "The expected state didn’t appear",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message, file: file, line: line)
    }

    nonisolated func makeSnapshot(width: Int = 360, height: Int = 180, scale: CGFloat = 2.0) throws -> MermaidSnapshot {
        let pxW = max(1, Int((CGFloat(width) * scale).rounded()))
        let pxH = max(1, Int((CGFloat(height) * scale).rounded()))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let pixels = try XCTUnwrap(ctx.data)
        memset(pixels, 220, ctx.bytesPerRow * pxH)
        let cgImage = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(
            MermaidSnapshot(cgImage: cgImage, intrinsicSize: CGSize(width: width, height: height), scale: scale)
        )
    }

    @MainActor
    func renderMarkdown(
        _ markdown: String,
        in root: URL,
        name: String = "note.md",
        theme: ResolvedThemeSnapshot = AppearancePreferences.default.snapshot(for: .light),
        width: CGFloat = 680
    ) async throws -> (loaded: LoadedDocument, rendered: RenderedMarkdownDocument) {
        _ = try writeUTF8(markdown, to: name, in: root)
        let library = LibraryRecord(displayName: "TestLib", rootPath: root.path)
        let docID = DocumentID(libraryID: library.id, relativePath: name)
        let loaded = try DocumentLoader.load(documentID: docID, in: library)
        let parsed = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(
            document: parsed,
            outline: loaded.outline,
            snapshot: theme,
            contentWidth: width
        )
        return (loaded, rendered)
    }

    @MainActor
    func installDiskVerifyCounter(on controller: DocumentReviewController) -> DiskVerifyCounter {
        let counter = DiskVerifyCounter()
        controller.diskVerifier = { documentID, library, expectedRevision in
            await counter.increment()
            return await DocumentReviewDiskVerifier.verifyOffMain(
                documentID: documentID,
                in: library,
                expectedRevision: expectedRevision
            )
        }
        return counter
    }

    @MainActor
    func makeGatedSaveSession(
        stateURL: URL,
        draftStore: EditorDraftStore,
        draftDebounceNanoseconds: UInt64 = 10_000_000
    ) -> (session: MarkdownEditorSession, entered: XCTestExpectation, releaseSave: DispatchSemaphore) {
        let entered = XCTestExpectation(description: "The save reached the disk write")
        let releaseSave = DispatchSemaphore(value: 0)
        let session = MarkdownEditorSession(
            stateURL: stateURL,
            draftStore: draftStore,
            draftDebounceNanoseconds: draftDebounceNanoseconds,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                pauseSave(entered: entered, until: releaseSave)
                return try HumanMarkdownSaveService.save(
                    library: library,
                    path: path,
                    expectedRevision: expectedRevision,
                    data: data,
                    stateURL: stateURL,
                    reauthorize: reauthorize
                )
            }
        )
        return (session, entered, releaseSave)
    }

    @MainActor
    func waitForSaveEntry(_ entered: XCTestExpectation, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(result, .completed, "The save never reached the disk write.", file: file, line: line)
        return result == .completed
    }
}

// MARK: - Editor Scratch Workspace

/// One saved library, with app state and drafts in a separate folder.
struct EditorScratchWorkspace {
    let rootURL: URL
    let stateURL: URL
    let libraryURL: URL
    let library: LibraryRecord
    let persistence: PersistenceStore
    let draftStore: EditorDraftStore
}

@MainActor
extension XCTestCase {
    /// Every call gets its own folder, removed after the test.
    func makeEditorScratchWorkspace(prefix: String, libraryName: String, bindRoot: Bool = false) throws -> EditorScratchWorkspace {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: rootURL) }
        let appSupportURL = rootURL.appendingPathComponent("AppSupport", isDirectory: true)
        let libraryURL = rootURL.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)

        let stateURL = appSupportURL.appendingPathComponent("state.json", isDirectory: false)
        var library = LibraryRecord(displayName: libraryName, rootPath: libraryURL.path)
        if bindRoot {
            library.rootIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: libraryURL))
        }
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id)))
        return EditorScratchWorkspace(
            rootURL: rootURL, stateURL: stateURL, libraryURL: libraryURL, library: library,
            persistence: persistence, draftStore: EditorDraftStore(stateURL: stateURL)
        )
    }

    func loadDocument(relativePath: String, in workspace: EditorScratchWorkspace) throws -> LoadedDocument {
        try DocumentLoader.load(documentID: DocumentID(libraryID: workspace.library.id, relativePath: relativePath), in: workspace.library)
    }
}

// MARK: - Opt-In Store & Polling Protocols

@MainActor
protocol AppStoreFactoryTestSupport: XCTestCase {}

extension AppStoreFactoryTestSupport {
    func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        selectedSidebar: SidebarSelection? = nil,
        currentDocument: DocumentID? = nil,
        baselines: [UUID: LibraryBaseline] = [:],
        changeMonitor: LibraryChangeMonitor = LibraryChangeMonitor(),
        autoLaunchRestore: Bool = false
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || !baselines.isEmpty || currentDocument != nil {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: selectedSidebar ?? libraries.first.map { .library($0.id) } ?? .allLibraries,
                    currentDocument: currentDocument,
                    appearance: .default
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: changeMonitor,
            reviewInboxStore: reviewStore,
            autoLaunchRestore: autoLaunchRestore
        )
        store.libraryBaselines = baselines
        return (store, persistence, reviewStore)
    }
}

@MainActor
protocol DocumentReviewStoreTestSupport: AppStoreFactoryTestSupport {}

extension DocumentReviewStoreTestSupport {
    func makeReviewFolders(in root: URL, library: String) throws -> (library: URL, appSupport: URL) {
        let libraryDir = root.appendingPathComponent(library, isDirectory: true)
        let appSupportDir = root.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        return (libraryDir, appSupportDir)
    }

    /// Pass the selection captured before the send so a later selection can’t replace it.
    @discardableResult
    func createAnnotation(
        _ body: String,
        audience: ReviewAnnotationAudience,
        on document: ReviewDocumentContext,
        selection: ReviewSelectionContext,
        using controller: DocumentReviewController
    ) async -> UUID {
        let operationID = UUID()
        controller.send(.createAnnotation(ReviewCreateAnnotationRequest(
            operationID: operationID, documentID: document.documentID, revision: document.version.currentRevision,
            selectionID: selection.selectionID, audience: audience, body: body
        )))
        await controller.waitForPendingTasks()
        return operationID
    }

    func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord]
    ) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        // Naming currentDocument selects the general factory.
        let made = try makeStore(appSupportDir: appSupportDir, libraries: libraries, currentDocument: nil)
        return (made.store, made.reviewStore)
    }
}

@MainActor
protocol SelectableReaderTestSupport: XCTestCase {}

extension SelectableReaderTestSupport {
    func makeThemeSnapshot() -> ResolvedThemeSnapshot {
        AppearancePreferences.default.snapshot(for: .light)
    }

    func makeSelectableReaderView(
        documentID: DocumentID? = nil,
        documentURL: URL? = nil,
        renderedDocument: RenderedMarkdownDocument?,
        sourceText: String?,
        sourceRevision: String?,
        documentFormat: DocumentFormat = .markdown,
        isSourceMode: Bool = false,
        themeSnapshot: ResolvedThemeSnapshot? = nil,
        findMatches: [NSRange] = [],
        activeFindMatchIndex: Int = 0,
        findRevision: Int = 0,
        controller: PassageSelectionController?
    ) -> SelectableReaderView {
        SelectableReaderView(
            documentID: documentID,
            documentURL: documentURL,
            renderedDocument: renderedDocument,
            sourceText: sourceText,
            sourceRevision: sourceRevision,
            documentFormat: documentFormat,
            isSourceMode: isSourceMode,
            themeSnapshot: themeSnapshot ?? makeThemeSnapshot(),
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            findRevision: findRevision,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: controller,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
    }

    func makeSelectableReaderHarness(
        documentID: DocumentID? = nil,
        documentURL: URL? = nil,
        renderedDocument: RenderedMarkdownDocument?,
        sourceText: String?,
        sourceRevision: String?,
        documentFormat: DocumentFormat = .markdown,
        isSourceMode: Bool = false,
        themeSnapshot: ResolvedThemeSnapshot? = nil,
        findMatches: [NSRange] = [],
        activeFindMatchIndex: Int = 0,
        findRevision: Int = 0,
        controller: PassageSelectionController?
    ) -> (view: SelectableReaderView, coordinator: SelectableReaderView.Coordinator, scrollView: NSScrollView) {
        let view = makeSelectableReaderView(
            documentID: documentID,
            documentURL: documentURL,
            renderedDocument: renderedDocument,
            sourceText: sourceText,
            sourceRevision: sourceRevision,
            documentFormat: documentFormat,
            isSourceMode: isSourceMode,
            themeSnapshot: themeSnapshot,
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            findRevision: findRevision,
            controller: controller
        )
        let coordinator = view.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(view)
        return (view, coordinator, scrollView)
    }
}

protocol TestRequestGate: Actor {
    func requestCount() -> Int
}

/// Hosts a SwiftUI view in an invisible window and drives it through accessibility.
@MainActor
final class HostedAccessibilityView<Content: View> {
    /// Keeps the window off screen, along with any sheet the view presents.
    private final class HiddenWindow: NSWindow {
        override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
            sheetWindow.alphaValue = 0
            super.beginSheet(sheetWindow, completionHandler: handler)
        }
    }

    private let previousAssistiveClient = TestAccessibility.isEnabled
    let host: NSHostingView<Content>
    let window: NSWindow

    init(_ content: Content, size: NSSize) {
        host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window = HiddenWindow(
            contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        TestAccessibility.isEnabled = true
    }

    func close() {
        window.close()
        TestAccessibility.isEnabled = previousAssistiveClient
    }

    /// Finds the first element whose label or title starts with `name`, in the view or in `root`.
    func element(_ role: NSAccessibility.Role, _ name: String, in root: NSView? = nil) -> AnyObject? {
        host.layoutSubtreeIfNeeded()
        return TestAccessibility.element(role, name, in: root ?? host)
    }
}

extension TestAccessibility {
    /// SwiftUI's nodes answer the accessibility methods without declaring NSAccessibilityProtocol.
    static func element(_ role: NSAccessibility.Role, _ name: String? = nil, in node: Any) -> AnyObject? {
        let node = node as AnyObject
        if node.accessibilityRole?() == role,
           name.map({ prefix in
               [node.accessibilityLabel?(), node.accessibilityTitle?()].contains { $0?.hasPrefix(prefix) == true }
           }) ?? true { return node }
        return (node.accessibilityChildren?() ?? []).lazy.compactMap { element(role, name, in: $0) }.first
    }
}

@MainActor
protocol BoolWaitUntilTestSupport: XCTestCase {}

extension BoolWaitUntilTestSupport {
    func waitForRequest(_ count: Int, on gate: some TestRequestGate, file: StaticString = #filePath, line: UInt = #line) async throws {
        guard await waitUntil(condition: { await gate.requestCount() >= count }) else {
            let actual = await gate.requestCount()
            XCTFail("Timed out waiting for \(type(of: gate)) request \(count), received \(actual)", file: file, line: line)
            throw CancellationError()
        }
    }

    func waitUntil(
        timeout: TimeInterval = 5.0,
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        if await condition() {
            return true
        }
        await Task.yield()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

@MainActor
protocol HTMLPassageWaitSupport: XCTestCase {}

extension HTMLPassageWaitSupport {
    func waitUntil(
        timeout: TimeInterval = 10.0,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }
}

@MainActor
protocol HTMLPassageHarnessSupport: HTMLPassageWaitSupport {}

extension HTMLPassageHarnessSupport {
    func makeWorkspace(_ prefix: String) throws -> (workspace: URL, root: URL, ruleDir: URL, appSupport: URL) {
        let raw = try makeTempDirectory(prefix: prefix)
        let workspace = LibraryFileSystem.canonicalDirectoryURL(for: raw)
        let root = workspace.appendingPathComponent("Reports", isDirectory: true)
        let ruleDir = workspace.appendingPathComponent("Rules", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [root, ruleDir, appSupport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return (workspace, root, ruleDir, appSupport)
    }

    func load(
        _ url: URL,
        root: URL,
        revision: String,
        nonce: Int = 0,
        preview: IsolatedHTMLPreviewController,
        bridge: PassageHTMLWebViewBridge,
        selection: PassageSelectionController
    ) async {
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: revision, retryNonce: nonce)
        preview.load(documentURL: url, libraryRootURL: root, contentRevision: revision, forceReload: nonce > 0)
        let ready = await waitUntil {
            selection.isReady && selection.activeDocumentIdentity?.contentRevision == revision
        }
        XCTAssertTrue(ready)
    }

    func nativeOverlay(in container: NSView) -> PassageHTMLHighlightOverlayView? {
        container.subviews.compactMap { $0 as? PassageHTMLHighlightOverlayView }.first
    }
}

/// Attaches the preview first because the bridge reads its navigation delegate.
@MainActor
func connectHTMLPreview(
    _ preview: IsolatedHTMLPreviewController,
    to bridge: PassageHTMLWebViewBridge,
    webView: WKWebView,
    selection: PassageSelectionController,
    colors: ThemePaletteColors
) {
    preview.attach(webView: webView)
    bridge.attach(webView: webView, selectionController: selection, themeColors: colors)
    preview.onDocumentNavigationDidFinish = { url, revision in
        bridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
    }
}

@MainActor
func forwardHTMLPreviewFailures(from preview: IsolatedHTMLPreviewController, to bridge: PassageHTMLWebViewBridge) {
    preview.onStateChange = { state in
        if case .failed(let failure) = state {
            bridge.handlePreviewFailure(reason: failure.message)
        }
    }
}

// MARK: - Shared Test Doubles

final class ScanBarrier: Sendable {
    private struct State: Sendable {
        var armed = false
        var hasEntered = false
        var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        var scanCountAfterArm = 0
    }

    private let state = Mutex(State())
    private let release = DispatchSemaphore(value: 0)

    func arm() {
        state.withLock { current in
            current.armed = true
            current.hasEntered = false
            current.scanCountAfterArm = 0
        }
    }

    func onBeforeOpenRoot() {
        let (shouldPause, waitersToResume) = state.withLock { current -> (Bool, [CheckedContinuation<Void, Never>]) in
            let pause = current.armed && current.scanCountAfterArm == 0
            if current.armed {
                current.scanCountAfterArm += 1
            }
            if pause {
                current.hasEntered = true
                let waiters = current.enteredWaiters
                current.enteredWaiters.removeAll()
                return (true, waiters)
            }
            return (false, [])
        }

        for waiter in waitersToResume {
            waiter.resume()
        }
        if shouldPause {
            release.wait()
        }
    }

    var scansSinceArm: Int {
        state.withLock { $0.scanCountAfterArm }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            let alreadyEntered = state.withLock { current -> Bool in
                if current.hasEntered {
                    return true
                }
                current.enteredWaiters.append(continuation)
                return false
            }
            if alreadyEntered {
                continuation.resume()
            }
        }
    }

    func releasePausedScan() {
        release.signal()
    }
}

actor DiskVerifyCounter {
    private(set) var count: Int = 0

    func increment() {
        count += 1
    }
}

@MainActor
final class StubHTMLPassageAdapter: PassageSurfaceAdapter {
    let surfaceKind: PassageSurfaceKind = .isolatedHTML
    var currentDocumentIdentity: PassageDocumentIdentity?

    var visibleText: String
    var selectionRange: NSRange?
    var selectionSource: PassageSelectionSource = .none
    var captureSnapshotCalls: Int = 0
    var captureVisibleTextCalls: Int = 0
    var appliedHighlightsHistory: [[PassageHighlight]] = []
    var onCapturePassageSnapshot: (@MainActor () async -> Void)?
    var capturedSnapshot: LibrarySnapshot?

    init(visibleText: String, identity: PassageDocumentIdentity) {
        self.visibleText = visibleText
        self.currentDocumentIdentity = identity
    }

    func capturePassageSnapshot(
        expectedGeneration: UInt64
    ) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
        captureSnapshotCalls += 1
        let capturedIdentity = currentDocumentIdentity
        let capturedVisibleText = visibleText
        let capturedRange = selectionRange
        let capturedSource = selectionSource
        let selectedText = capturedRange.map { (capturedVisibleText as NSString).substring(with: $0) }

        if let hook = onCapturePassageSnapshot {
            onCapturePassageSnapshot = nil
            await hook()
        }

        return .success(
            PassageDocumentSnapshot(
                surface: .isolatedHTML,
                documentGeneration: expectedGeneration,
                documentURL: capturedIdentity?.documentURL,
                contentRevision: capturedIdentity?.contentRevision,
                visibleText: capturedVisibleText,
                selectionRange: capturedRange,
                selectedText: selectedText,
                selectionSource: capturedSource
            )
        )
    }

    func captureVisibleDocumentText(
        expectedGeneration: UInt64
    ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        captureVisibleTextCalls += 1
        return .success(
            PassageVisibleTextSnapshot(
                surface: .isolatedHTML,
                documentGeneration: expectedGeneration,
                documentURL: currentDocumentIdentity?.documentURL,
                contentRevision: currentDocumentIdentity?.contentRevision,
                visibleText: visibleText
            )
        )
    }

    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        appliedHighlightsHistory.append(highlights)
        return .success(
            PassageHighlightResult(
                documentGeneration: expectedGeneration,
                appliedCount: highlights.count,
                skippedOutOfBoundsCount: 0,
                mode: .cssCustomHighlight
            )
        )
    }

    func jump(
        to range: NSRange,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        .success(
            PassageNavigationResult(
                documentGeneration: expectedGeneration,
                surface: .isolatedHTML,
                resolvedRange: range,
                didScroll: true,
                highlightMode: .cssCustomHighlight
            )
        )
    }

    func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        .failure(.unsupportedInCurrentSurface(operation: "jumpToRenderedParagraph", surface: .isolatedHTML))
    }

    func clearSelection(expectedGeneration: UInt64) async {
        selectionRange = nil
        selectionSource = .none
    }
}
