import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import NeonInkMCP
@testable import NeonInkRendering
import Synchronization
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
    let forbiddenTopLevel = ["MCP", "Review", "Annotations", "RevisionReview", "state.json", "search.sqlite"]
    for root in roots {
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        for name in forbiddenTopLevel {
            XCTAssertFalse(entries.contains(name), "Metadata '\(name)' leaked into \(root.path)", file: file, line: line)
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

nonisolated func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
    let scanner = LibrarySnapshotScanner()
    return try await scanner.scanSnapshot(for: library).get()
}

// MARK: - Shared XCTestCase Helpers

extension XCTestCase {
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

    nonisolated func directorySnapshot(at root: URL) throws -> [String: Data] {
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
        let scanner = LibrarySnapshotScanner()
        let snapshot = try await scanner.scanSnapshot(for: library).get()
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

// MARK: - Opt-In Store & Polling Protocols

@MainActor
protocol AppStoreFactoryTestSupport: XCTestCase {}

extension AppStoreFactoryTestSupport {
    func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        currentDocument: DocumentID? = nil,
        baselines: [UUID: LibraryBaseline] = [:],
        autoLaunchRestore: Bool = false
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || !baselines.isEmpty || currentDocument != nil {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                    currentDocument: currentDocument,
                    appearance: .default
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: autoLaunchRestore
        )
        store.libraryBaselines = baselines
        return (store, persistence, reviewStore)
    }
}

@MainActor
protocol DocumentReviewStoreTestSupport: XCTestCase {}

extension DocumentReviewStoreTestSupport {
    func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord]
    ) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: libraries,
                selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                currentDocument: nil,
                appearance: .default
            )
        )
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, reviewStore)
    }
}

protocol TestRequestGate: Actor {
    func requestCount() -> Int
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

    func waitUntil(
        timeoutSeconds: TimeInterval,
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        await waitUntil(timeout: timeoutSeconds, condition: condition)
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
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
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
