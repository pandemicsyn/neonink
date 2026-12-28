import CoreGraphics
import Darwin
import Foundation
import NeonInkCore
@testable import NeonInkRendering
import XCTest

actor ControllableMermaidRenderer: MermaidSnapshotRendering {
    nonisolated let rendererVersion = "fake-v1"
    private var startedSources: [String] = []
    private var failNext = false
    private var paused = false
    private var pauseGates: [CheckedContinuation<Void, Never>] = []
    nonisolated let firstStart = OneShotTestSignal()

    func setPaused(_ value: Bool) { paused = value }
    func setFailNext(_ value: Bool) { failNext = value }
    func recordedStarts() -> [String] { startedSources }

    func releaseAll() {
        while !pauseGates.isEmpty { pauseGates.removeFirst().resume() }
    }

    func render(source: String, theme: MermaidThemeStyle, targetWidth: CGFloat, scale: CGFloat) async -> Result<MermaidSnapshot, MermaidFailureReason> {
        startedSources.append(source)
        if startedSources.count == 1 { firstStart.signal() }

        if paused {
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if Task.isCancelled { cont.resume(); return }
                    pauseGates.append(cont)
                }
            } onCancel: {
                Task { await self.releaseAll() }
            }
        }
        if Task.isCancelled { return .failure(.renderFailed("Cancelled")) }
        if failNext {
            failNext = false
            return .failure(.renderFailed("Syntax error"))
        }
        let color: (UInt8, UInt8, UInt8) = theme.appearance == .dark ? (30, 34, 42) : (240, 244, 250)
        guard let snap = Self.makeSnapshot(width: 240, height: 120, scale: scale, rgb: color) else {
            return .failure(.renderFailed("Failed to synthesize test PNG"))
        }
        return .success(snap)
    }

    static func makeSnapshot(width: Int, height: Int, scale: CGFloat, rgb: (UInt8, UInt8, UInt8)) -> MermaidSnapshot? {
        let pxW = max(1, Int((CGFloat(width) * scale).rounded()))
        let pxH = max(1, Int((CGFloat(height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.setFillColor(red: CGFloat(rgb.0) / 255, green: CGFloat(rgb.1) / 255, blue: CGFloat(rgb.2) / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        guard let cg = ctx.makeImage() else { return nil }
        return MermaidSnapshot(cgImage: cg, intrinsicSize: CGSize(width: width, height: height), scale: scale)
    }
}

/// A request the service has already queued or joined, with its eventual outcome.
@MainActor
private final class RegisteredRequest {
    private(set) var outcome: MermaidSnapshotOutcome?
    private(set) var task: Task<Void, Never>?
    let finished = XCTestExpectation(description: "Mermaid request finished")

    /// Without a disk cache, `snapshot(for:)` registers its waiter before it first suspends.
    /// The caller cannot resume on the main actor until then, so no yields are needed.
    static func start(_ request: MermaidSnapshotRequest, on service: MermaidSnapshotService) async -> RegisteredRequest {
        let registered = RegisteredRequest()
        await withCheckedContinuation { started in
            registered.task = Task { @MainActor in
                started.resume()
                registered.outcome = await service.snapshot(for: request)
                registered.finished.fulfill()
            }
        }
        return registered
    }

    var renderedFresh: Bool {
        if case .snapshot(_, fromCache: false) = outcome { return true }
        return false
    }

    var isStale: Bool {
        if case .stale = outcome { return true }
        return false
    }

    var isCancelled: Bool {
        if case .cancelled = outcome { return true }
        return false
    }
}

final class MermaidSnapshotServiceTests: XCTestCase {
    func testFakeSnapshotPreservesOpaquePixelsAcrossPNGRoundTrip() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        for scale in [CGFloat(1), CGFloat(2)] {
            let snapshot = try XCTUnwrap(ControllableMermaidRenderer.makeSnapshot(width: 4, height: 3, scale: scale, rgb: (30, 34, 42)))
            let decoded = try XCTUnwrap(MermaidSnapshot(pngData: snapshot.pngData, intrinsicSize: snapshot.intrinsicSize, scale: scale))
            for image in [snapshot.cgImage, decoded.cgImage] {
                XCTAssertEqual(image.width, 4 * Int(scale))
                XCTAssertEqual(image.height, 3 * Int(scale))
                let context = try XCTUnwrap(CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let pixel = try withExtendedLifetime(context) {
                    Array(UnsafeRawBufferPointer(start: try XCTUnwrap(context.data), count: 4))
                }
                XCTAssertEqual(pixel, [30, 34, 42, 255])
            }
        }
    }

    func testCacheKeyVariesAcrossSourceVersionThemeScaleAndWidth() {
        let base = MermaidCacheKey(source: "graph TD\nA-->B", rendererVersion: "v1", theme: .lightDefault, scale: 2.0, width: 720)
        XCTAssertNotEqual(base, MermaidCacheKey(source: "graph TD\nA-->B ", rendererVersion: "v1", theme: .lightDefault, scale: 2.0, width: 720))
        XCTAssertNotEqual(base, MermaidCacheKey(source: "graph TD\nA-->B", rendererVersion: "v2", theme: .lightDefault, scale: 2.0, width: 720))
        XCTAssertNotEqual(base, MermaidCacheKey(source: "graph TD\nA-->B", rendererVersion: "v1", theme: .darkDefault, scale: 2.0, width: 720))
        XCTAssertNotEqual(base, MermaidCacheKey(source: "graph TD\nA-->B", rendererVersion: "v1", theme: .lightDefault, scale: 1.0, width: 720))
        XCTAssertNotEqual(base, MermaidCacheKey(source: "graph TD\nA-->B", rendererVersion: "v1", theme: .lightDefault, scale: 2.0, width: 640))
    }

    @MainActor
    func testRepeatedReadsUseMemoryAndPersistentDiskCache() async throws {
        let cacheDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid").appendingPathComponent("MermaidCache", isDirectory: true)
        let renderer1 = ControllableMermaidRenderer()
        let service1 = MermaidSnapshotService(renderer: renderer1, cacheDirectoryURL: cacheDir)
        let req = MermaidSnapshotRequest(source: "graph LR\nA-->B", theme: .lightDefault, targetWidth: 680, scale: 2.0)

        XCTAssertNil(service1.cachedSnapshot(for: req))
        guard case .snapshot(let first, let firstFromCache) = await service1.snapshot(for: req) else {
            return XCTFail("Expected rendered snapshot")
        }
        XCTAssertFalse(firstFromCache)
        XCTAssertEqual(first.intrinsicSize, CGSize(width: 240, height: 120))
        XCTAssertNotNil(service1.cachedSnapshot(for: req))

        // A disk read refreshes the record's date. A memory hit must not touch it.
        let record = cacheDir.appendingPathComponent("\(service1.cacheKey(for: req).digest).mermaid")
        try setModified(record, Date(timeIntervalSince1970: 1_000_000))
        let backdated = try modified(record)

        guard case .snapshot(_, let secondFromCache) = await service1.snapshot(for: req) else {
            return XCTFail("Expected memory cache hit")
        }
        XCTAssertTrue(secondFromCache)
        let starts1 = await renderer1.recordedStarts()
        XCTAssertEqual(starts1.count, 1)
        XCTAssertEqual(try modified(record), backdated)

        // Fresh service instance reuses persistent disk cache without invoking renderer.
        let renderer2 = ControllableMermaidRenderer()
        let service2 = MermaidSnapshotService(renderer: renderer2, cacheDirectoryURL: cacheDir)
        guard case .snapshot(let diskSnap, let diskHit) = await service2.snapshot(for: req) else {
            return XCTFail("Expected persistent disk cache hit")
        }
        XCTAssertTrue(diskHit)
        XCTAssertEqual(diskSnap.intrinsicSize, first.intrinsicSize)
        XCTAssertEqual(diskSnap.pngData, first.pngData)
        let starts2 = await renderer2.recordedStarts()
        XCTAssertTrue(starts2.isEmpty)
        XCTAssertGreaterThan(try modified(record), backdated)

        XCTAssertTrue(MermaidSnapshotConfiguration.defaultCacheDirectoryURL().path.contains("Application Support/NeonInk/Caches/Mermaid"))
    }

    @MainActor
    func testCoalescingAndVisiblePriorityOrdering() async {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(
            renderer: renderer,
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 0, maxDiskBytes: 0)
        )

        let activeReq = MermaidSnapshotRequest(source: "graph TD\nActive-->1", theme: .lightDefault, targetWidth: 600, priority: .visible)
        let bgReq = MermaidSnapshotRequest(source: "graph TD\nBg-->2", theme: .lightDefault, targetWidth: 600, priority: .background)
        let visReq = MermaidSnapshotRequest(source: "graph TD\nVis-->3", theme: .lightDefault, targetWidth: 600, priority: .visible)

        let activeTask = Task { await service.snapshot(for: activeReq) }
        guard await renderer.firstStart.wait() else {
            activeTask.cancel()
            await renderer.setPaused(false)
            await renderer.releaseAll()
            return XCTFail("The first Mermaid render never started")
        }

        let bgTask = Task { await service.snapshot(for: bgReq) }
        let visTask1 = Task { await service.snapshot(for: visReq) }
        let visTask2 = Task { await service.snapshot(for: visReq) }
        await Task.yield()
        await Task.yield()

        await renderer.setPaused(false)
        await renderer.releaseAll()

        let outcomes = await [activeTask.value, visTask1.value, visTask2.value, bgTask.value]
        for outcome in outcomes {
            guard case .snapshot = outcome else { return XCTFail("Expected snapshot outcome") }
        }
        let order = await renderer.recordedStarts()
        XCTAssertEqual(order, [activeReq.source, visReq.source, bgReq.source])
    }

    @MainActor
    func testInvalidInputAndRenderFailureFallbackToSourceWithoutCaching() async throws {
        let cacheDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid").appendingPathComponent("FailCache", isDirectory: true)
        let renderer = ControllableMermaidRenderer()
        let service = MermaidSnapshotService(
            renderer: renderer,
            cacheDirectoryURL: cacheDir,
            configuration: MermaidSnapshotConfiguration(maxSourceBytes: 64)
        )

        if case .fallbackToSource(_, .emptySource) = await service.snapshot(for: MermaidSnapshotRequest(source: "  \n ", theme: .lightDefault, targetWidth: 600)) {} else {
            XCTFail("Expected emptySource fallback")
        }
        let oversized = String(repeating: "A", count: 80)
        if case .fallbackToSource(let src, .sourceTooLarge(actualBytes: 80, maxBytes: 64)) = await service.snapshot(for: MermaidSnapshotRequest(source: oversized, theme: .lightDefault, targetWidth: 600)) {
            XCTAssertEqual(src, oversized)
        } else { XCTFail("Expected sourceTooLarge fallback") }
        if case .fallbackToSource(_, .invalidDimensions) = await service.snapshot(for: MermaidSnapshotRequest(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 50)) {} else {
            XCTFail("Expected invalidDimensions fallback")
        }
        let startsBefore = await renderer.recordedStarts()
        XCTAssertTrue(startsBefore.isEmpty)
        let started = await renderer.firstStart.wait(timeout: .zero)
        XCTAssertFalse(started, "Invalid requests must leave the render start signal unset")

        let validReq = MermaidSnapshotRequest(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 600)
        await renderer.setFailNext(true)
        if case .fallbackToSource(let src, .renderFailed) = await service.snapshot(for: validReq) {
            XCTAssertEqual(src, validReq.source)
        } else { XCTFail("Expected renderFailed fallback") }
        XCTAssertNil(service.cachedSnapshot(for: validReq))

        if case .snapshot(_, let fromCache) = await service.snapshot(for: validReq) {
            XCTAssertFalse(fromCache)
        } else { XCTFail("Retry after failure should succeed") }
    }

    @MainActor
    func testCancellationAndStaleGenerations() async throws {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(
            renderer: renderer,
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 0, maxDiskBytes: 0)
        )
        let scopeID = UUID()

        let activeReq = MermaidSnapshotRequest(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 600, scopeID: scopeID, generation: 0)
        let queuedReq = MermaidSnapshotRequest(source: "graph TD\nC-->D", theme: .lightDefault, targetWidth: 600, scopeID: scopeID, generation: 0)

        let cancelled = await RegisteredRequest.start(activeReq, on: service)
        try await waitForFirstStart(renderer)
        let sibling = await RegisteredRequest.start(activeReq, on: service)
        let queued = await RegisteredRequest.start(queuedReq, on: service)

        // Cancel one coalesced waiter; sibling stays alive.
        cancelled.task?.cancel()
        await fulfillment(of: [cancelled.finished], timeout: 5)
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertNil(sibling.outcome)

        // Advancing scope generation marks remaining old-generation waiters stale and drops queued render.
        let nextGen = service.advanceGeneration(for: scopeID)
        XCTAssertEqual(nextGen, 1)
        await fulfillment(of: [sibling.finished, queued.finished], timeout: 5)
        XCTAssertTrue(sibling.isStale)
        XCTAssertTrue(queued.isStale)
        XCTAssertNil(service.cachedSnapshot(for: activeReq))

        await renderer.setPaused(false)
        await renderer.releaseAll()
        let freshReq = MermaidSnapshotRequest(source: "graph TD\nNew-->Doc", theme: .darkDefault, targetWidth: 600, scopeID: scopeID, generation: nextGen)
        let fresh = await RegisteredRequest.start(freshReq, on: service)
        await fulfillment(of: [fresh.finished], timeout: 5)
        XCTAssertTrue(fresh.renderedFresh)
        let starts = await renderer.recordedStarts()
        XCTAssertEqual(starts, [activeReq.source, freshReq.source])
        XCTAssertNotNil(service.cachedSnapshot(for: freshReq))
        service.advanceGeneration(for: scopeID)
        XCTAssertNil(service.cachedSnapshot(for: freshReq))
    }

    /// Neither cache can answer, so every success must come from a render.
    private static let uncached = MermaidSnapshotConfiguration(maxMemoryEntries: 0, maxDiskEntries: 0, maxDiskBytes: 0)

    private func request(_ name: String, priority: MermaidRenderPriority = .visible, scopeID: UUID? = nil) -> MermaidSnapshotRequest {
        MermaidSnapshotRequest(source: "graph TD\n\(name)-->End", theme: .lightDefault, targetWidth: 600, priority: priority, scopeID: scopeID)
    }

    @MainActor
    private func waitForFirstStart(_ renderer: ControllableMermaidRenderer) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await renderer.recordedStarts().isEmpty {
            guard ContinuousClock.now < deadline else {
                await renderer.setPaused(false)
                await renderer.releaseAll()
                XCTFail("The first Mermaid render never started")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func setModified(_ file: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private func modified(_ file: URL) throws -> Date {
        try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    }

    @MainActor
    func testVisibleDuplicatesShareOneQueuedRender() async throws {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(renderer: renderer, configuration: Self.uncached)
        let active = await RegisteredRequest.start(request("Active"), on: service)
        try await waitForFirstStart(renderer)
        let background = await RegisteredRequest.start(request("Background", priority: .background), on: service)
        let first = await RegisteredRequest.start(request("Visible"), on: service)
        let second = await RegisteredRequest.start(request("Visible"), on: service)

        await renderer.setPaused(false)
        await renderer.releaseAll()
        await fulfillment(of: [active, background, first, second].map { $0.finished }, timeout: 5)
        XCTAssertTrue(first.renderedFresh)
        XCTAssertTrue(second.renderedFresh)
        XCTAssertTrue(background.renderedFresh)
        let starts = await renderer.recordedStarts()
        XCTAssertEqual(starts, ["Active", "Visible", "Background"].map { request($0).source })
    }

    @MainActor
    func testPrefetchThatBecomesVisibleRendersNext() async throws {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(renderer: renderer, configuration: Self.uncached)
        let active = await RegisteredRequest.start(request("Active"), on: service)
        try await waitForFirstStart(renderer)
        let first = await RegisteredRequest.start(request("First", priority: .prefetch), on: service)
        let second = await RegisteredRequest.start(request("Second", priority: .prefetch), on: service)
        service.updatePriority(.visible, for: service.cacheKey(for: request("Second")))

        await renderer.setPaused(false)
        await renderer.releaseAll()
        await fulfillment(of: [active, first, second].map { $0.finished }, timeout: 5)
        let starts = await renderer.recordedStarts()
        XCTAssertEqual(starts, ["Active", "Second", "First"].map { request($0).source })
    }

    @MainActor
    func testCancellingOneReaderKeepsTheRenderForAnother() async throws {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(renderer: renderer, configuration: Self.uncached)
        let cancelled = await RegisteredRequest.start(request("Shared"), on: service)
        try await waitForFirstStart(renderer)
        let sibling = await RegisteredRequest.start(request("Shared"), on: service)

        cancelled.task?.cancel()
        await fulfillment(of: [cancelled.finished], timeout: 5)
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertNil(sibling.outcome)

        await renderer.setPaused(false)
        await renderer.releaseAll()
        await fulfillment(of: [sibling.finished], timeout: 5)
        XCTAssertTrue(sibling.renderedFresh)
        let starts = await renderer.recordedStarts()
        XCTAssertEqual(starts, [request("Shared").source])
    }

    @MainActor
    func testNewGenerationRetiresActiveAndQueuedRequests() async throws {
        let renderer = ControllableMermaidRenderer()
        await renderer.setPaused(true)
        let service = MermaidSnapshotService(renderer: renderer, configuration: Self.uncached)
        let scopeID = UUID()
        let active = await RegisteredRequest.start(request("Active", scopeID: scopeID), on: service)
        try await waitForFirstStart(renderer)
        let queued = await RegisteredRequest.start(request("Queued", scopeID: scopeID), on: service)
        XCTAssertNil(active.outcome)
        XCTAssertNil(queued.outcome)

        service.advanceGeneration(for: scopeID)
        await fulfillment(of: [active.finished, queued.finished], timeout: 5)
        XCTAssertTrue(active.isStale)
        XCTAssertTrue(queued.isStale)

        // A later request proves the queue moved on without the retired one.
        await renderer.setPaused(false)
        await renderer.releaseAll()
        let next = await RegisteredRequest.start(request("Next"), on: service)
        await fulfillment(of: [next.finished], timeout: 5)
        XCTAssertTrue(next.renderedFresh)
        let starts = await renderer.recordedStarts()
        XCTAssertEqual(starts, ["Active", "Next"].map { request($0).source })
    }

    func testDiskCacheBoundsPermissionsSymlinkRefusalAndCorruptionRecovery() async throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid")
        let cacheDir = root.appendingPathComponent("PrivateCache", isDirectory: true)
        let cfg = MermaidSnapshotConfiguration(maxDiskEntries: 2, maxDiskBytes: 64 * 1024 * 1024)
        let cache = MermaidSnapshotDiskCache(cacheDirectoryURL: cacheDir, configuration: cfg)

        let snap = try XCTUnwrap(ControllableMermaidRenderer.makeSnapshot(width: 100, height: 60, scale: 1.0, rgb: (40, 80, 120)))
        let k1 = MermaidCacheKey(source: "A", rendererVersion: "v1", theme: .lightDefault, scale: 1, width: 400)
        let k2 = MermaidCacheKey(source: "B", rendererVersion: "v1", theme: .lightDefault, scale: 1, width: 400)
        let k3 = MermaidCacheKey(source: "C", rendererVersion: "v1", theme: .lightDefault, scale: 1, width: 400)

        await cache.store(snap, for: k1)
        await cache.store(snap, for: k2)
        try setModified(cacheDir.appendingPathComponent("\(k1.digest).mermaid"), Date(timeIntervalSince1970: 1_000_000))
        try setModified(cacheDir.appendingPathComponent("\(k2.digest).mermaid"), Date(timeIntervalSince1970: 2_000_000))
        // Reading k1 makes k2 the least recently used, although k1 was stored first.
        let reread = await cache.load(for: k1)
        XCTAssertNotNil(reread)
        await cache.store(snap, for: k3)

        // Verify 0o700 dir and 0o600 file permissions, plus LRU eviction of k2.
        var dirStat = stat()
        XCTAssertEqual(Darwin.lstat(cacheDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)
        let file3 = cacheDir.appendingPathComponent("\(k3.digest).mermaid")
        var fileStat = stat()
        XCTAssertEqual(Darwin.lstat(file3.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)

        let loaded1 = await cache.load(for: k1)
        let loaded2 = await cache.load(for: k2)
        let loaded3 = await cache.load(for: k3)
        XCTAssertNotNil(loaded1)
        XCTAssertNil(loaded2)
        XCTAssertNotNil(loaded3)

        // Corrupt k3 payload -> self-heals to nil and removes bad file.
        try Data("corrupted".utf8).write(to: file3)
        let loadedCorrupt = await cache.load(for: k3)
        XCTAssertNil(loadedCorrupt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file3.path))

        // Symlink cache directory must be refused cleanly.
        let linkDir = root.appendingPathComponent("SymlinkCache", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: cacheDir)
        let linkCache = MermaidSnapshotDiskCache(cacheDirectoryURL: linkDir, configuration: cfg)
        let loadedViaLink = await linkCache.load(for: k1)
        XCTAssertNil(loadedViaLink)
        let loadedDirectly = await cache.load(for: k1)
        XCTAssertNotNil(loadedDirectly)
    }

    func testDiskCacheEvictsByTotalSizeBelowTheEntryLimit() async throws {
        let cacheDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid").appendingPathComponent("Cache", isDirectory: true)
        let snapshot = try XCTUnwrap(ControllableMermaidRenderer.makeSnapshot(width: 100, height: 60, scale: 1, rgb: (40, 80, 120)))
        // Each record is the PNG after a 64-byte header.
        let budget = 2 * (snapshot.pngData.count + 64)
        let cache = MermaidSnapshotDiskCache(cacheDirectoryURL: cacheDir, configuration: .init(maxDiskEntries: 4, maxDiskBytes: budget))
        let keys = ["A", "B", "C"].map { MermaidCacheKey(source: $0, rendererVersion: "v1", theme: .lightDefault, scale: 1, width: 400) }
        for (index, key) in keys.enumerated() {
            await cache.store(snapshot, for: key)
            try setModified(cacheDir.appendingPathComponent("\(key.digest).mermaid"), Date(timeIntervalSince1970: Double(index + 1) * 1_000_000))
        }
        let files = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), Set(keys.dropFirst().map { "\($0.digest).mermaid" }))
        XCTAssertEqual(try files.map { try Data(contentsOf: $0).count }.reduce(0, +), budget)
    }

    func testEvictionContinuesAfterImmutableOldestEntry() async throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid")
        let cache = MermaidSnapshotDiskCache(cacheDirectoryURL: root, configuration: .init(maxDiskEntries: 2))
        let snapshot = try XCTUnwrap(ControllableMermaidRenderer.makeSnapshot(width: 100, height: 60, scale: 1, rgb: (40, 80, 120)))
        let keys = ["old", "middle", "new"].map { MermaidCacheKey(source: $0, rendererVersion: "1", theme: .lightDefault, scale: 1, width: 400) }
        let paths = keys.map { root.appendingPathComponent($0.digest + ".mermaid").path }
        await cache.store(snapshot, for: keys[0])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: paths[0])
        XCTAssertEqual(chflags(paths[0], UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(paths[0], 0) }
        await cache.store(snapshot, for: keys[1])
        await cache.store(snapshot, for: keys[2])
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths[0]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths[1]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths[2]))
    }

    func testCacheValidatesDimensionsAndEntryOwnership() async throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaid")
        let cache = MermaidSnapshotDiskCache(cacheDirectoryURL: root, configuration: .init(maxDiskEntries: 1))
        let snapshot = try XCTUnwrap(ControllableMermaidRenderer.makeSnapshot(width: 100, height: 60, scale: 1, rgb: (40, 80, 120)))
        func key(_ width: CGFloat) -> MermaidCacheKey {
            MermaidCacheKey(source: "A", rendererVersion: "1", theme: .lightDefault, scale: 1, width: width)
        }
        XCTAssertNotEqual(key(.greatestFiniteMagnitude), key(400))
        XCTAssertNotEqual(key(400.1), key(400.2))
        XCTAssertNil(MermaidSnapshot(pngData: snapshot.pngData, intrinsicSize: CGSize(width: 9_999, height: 60), scale: 1))
        let prefix = "." + key(400).digest + ".mermaid."
        let abandoned = root.appendingPathComponent(prefix + UUID().uuidString + ".tmp")
        let recent = root.appendingPathComponent(prefix + UUID().uuidString + ".tmp")
        let keep = ["keep.tmp", "keep.mermaid", prefix + "invalid.tmp", ".invalid.mermaid." + UUID().uuidString + ".tmp"].map { root.appendingPathComponent($0) }
        func writeOldFile(_ file: URL) throws {
            try Data([1]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: file.path)
        }
        for file in keep + [abandoned] { try writeOldFile(file) }
        try Data([1]).write(to: recent)
        await cache.store(snapshot, for: key(400))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        let file = root.appendingPathComponent(key(400).digest + ".mermaid")
        let renamed = root.appendingPathComponent(key(500).digest + ".mermaid")
        var data = try Data(contentsOf: file)
        try data.write(to: renamed)
        let wrongKey = await cache.load(for: key(500))
        XCTAssertNil(wrongKey)
        data[14] ^= 1
        try data.write(to: file)
        let wrongWidth = await cache.load(for: key(400))
        XCTAssertNil(wrongWidth)
        await cache.store(snapshot, for: key(400))
        try writeOldFile(abandoned)
        await cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        for file in keep { XCTAssertEqual(try Data(contentsOf: file), Data([1])) }
    }

    func testMidtonePaletteUsesReadableInkOnNodesAndBackground() throws {
        var colors = AppearancePreferences.default.resolvedColors(for: .light)
        colors.readerBackground = try XCTUnwrap(HexColor("#777777"))
        colors.codeBackground = colors.readerBackground
        colors.text = try XCTUnwrap(HexColor("#FFFFFF"))
        let theme = MermaidThemeStyle(appearance: .light, colors: colors)
        XCTAssertTrue(theme.isReadable)
        XCTAssertEqual(theme.themeVariables()["primaryTextColor"], "#000000")
        XCTAssertEqual(theme.themeVariables()["textColor"], "#000000")
    }

    func testThemeStyleLightAndDarkReadability() throws {
        XCTAssertTrue(MermaidThemeStyle.lightDefault.isReadable)
        XCTAssertTrue(MermaidThemeStyle.darkDefault.isReadable)
        var broken = AppearancePreferences.default.resolvedColors(for: .dark)
        broken.text = broken.readerBackground
        broken.mutedText = broken.readerBackground
        broken.border = broken.readerBackground
        let guarded = MermaidThemeStyle(appearance: .dark, colors: broken)
        XCTAssertTrue(guarded.isReadable)

        // Check the colors Mermaid receives as well as the resolved palette.
        let variables = guarded.themeVariables()
        func contrast(_ ink: String, on surface: String) throws -> Double {
            let color = try XCTUnwrap(variables[ink].flatMap { HexColor($0) }, ink)
            return color.contrastRatio(with: try XCTUnwrap(variables[surface].flatMap { HexColor($0) }, surface))
        }
        XCTAssertGreaterThanOrEqual(try contrast("textColor", on: "background"), 4.5)
        XCTAssertGreaterThanOrEqual(try contrast("primaryTextColor", on: "primaryColor"), 4.5)
        XCTAssertGreaterThanOrEqual(try contrast("lineColor", on: "background"), 3)
    }
}
