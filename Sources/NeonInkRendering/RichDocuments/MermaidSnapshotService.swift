import CoreGraphics
import Foundation
import NeonInkCore

/// Async Mermaid snapshot service: synchronous memory LRU hits, private persistent disk cache,
/// request coalescing, visible-priority scheduling, source fallback, cancellation, and staleness.
@MainActor
public final class MermaidSnapshotService {
    public let configuration: MermaidSnapshotConfiguration
    public var rendererVersion: String { renderer.rendererVersion }

    private let renderer: any MermaidSnapshotRendering
    private let diskCache: MermaidSnapshotDiskCache?
    private typealias Waiter = (scopeID: UUID?, generation: UInt64, cont: CheckedContinuation<MermaidSnapshotOutcome, Never>)

    private final class Job {
        let key: MermaidCacheKey
        let request: MermaidSnapshotRequest
        let sequence: UInt64
        var priority: MermaidRenderPriority
        var waiters: [UUID: Waiter]
        var task: Task<Void, Never>?
        var isRendering = false
        var wasAborted = false

        init(_ key: MermaidCacheKey, _ request: MermaidSnapshotRequest, _ sequence: UInt64, _ id: UUID, _ waiter: Waiter) {
            self.key = key
            self.request = request
            self.sequence = sequence
            self.priority = request.priority
            self.waiters = [id: waiter]
        }
    }

    private var memoryCache: [MermaidCacheKey: (snapshot: MermaidSnapshot, bytes: Int, seq: UInt64)] = [:]
    private var memoryBytes = 0
    private var memorySeq: UInt64 = 0
    private var enqueueSeq: UInt64 = 0
    private var scopeGenerations: [UUID: UInt64] = [:]
    private var jobsByKey: [MermaidCacheKey: Job] = [:]
    private var queuedJobs: [Job] = []
    private var activeJob: Job?
    private var waiterJobs: [UUID: Job] = [:]
    private var isInvalidated = false

    public init(
        renderer: (any MermaidSnapshotRendering)? = nil,
        diskCache: MermaidSnapshotDiskCache? = nil,
        cacheDirectoryURL: URL? = nil,
        configuration: MermaidSnapshotConfiguration = .default
    ) {
        self.configuration = configuration
        self.renderer = renderer ?? MermaidWebViewSnapshotRenderer(configuration: configuration)
        self.diskCache = diskCache ?? (configuration.maxDiskEntries > 0 && configuration.maxDiskBytes > 0
            ? MermaidSnapshotDiskCache(cacheDirectoryURL: cacheDirectoryURL ?? MermaidSnapshotConfiguration.defaultCacheDirectoryURL(), configuration: configuration)
            : nil)
    }

    public func cacheKey(for request: MermaidSnapshotRequest) -> MermaidCacheKey {
        MermaidCacheKey(source: request.source, rendererVersion: renderer.rendererVersion, theme: request.theme, scale: request.scale, width: request.targetWidth)
    }

    public func cachedSnapshot(for request: MermaidSnapshotRequest) -> MermaidSnapshot? {
        guard !isInvalidated, !Task.isCancelled, validate(request) == nil else { return nil }
        if let scope = request.scopeID, request.generation < (scopeGenerations[scope] ?? 0) { return nil }
        return lookupMemory(for: cacheKey(for: request))
    }

    public func snapshot(for request: MermaidSnapshotRequest) async -> MermaidSnapshotOutcome {
        if isInvalidated || Task.isCancelled { return .cancelled }
        if let scopeID = request.scopeID, request.generation < (scopeGenerations[scopeID] ?? 0) { return .stale }
        if let failure = validate(request) { return .fallbackToSource(source: request.source, reason: failure) }
        let key = cacheKey(for: request)
        if let fast = fastOutcome(for: request, key: key) { return fast }

        if jobsByKey[key] == nil, let loaded = await diskCache?.load(for: key) {
            if let fast = fastOutcome(for: request, key: key) { return fast }
            storeMemory(loaded, for: key)
            return .snapshot(loaded, fromCache: true)
        }
        if let fast = fastOutcome(for: request, key: key) { return fast }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if let fast = fastOutcome(for: request, key: key) { cont.resume(returning: fast); return }
                let waiter: Waiter = (request.scopeID, request.generation, cont)
                if let existing = jobsByKey[key], !existing.wasAborted {
                    existing.waiters[waiterID] = waiter
                    waiterJobs[waiterID] = existing
                    if request.priority > existing.priority { existing.priority = request.priority }
                    return
                }
                enqueueSeq &+= 1
                let job = Job(key, request, enqueueSeq, waiterID, waiter)
                jobsByKey[key] = job
                waiterJobs[waiterID] = job
                queuedJobs.append(job)
                drainQueue()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.retireWaiter(id: waiterID, outcome: .cancelled) }
        }
    }

    @discardableResult
    public func advanceGeneration(for scopeID: UUID) -> UInt64 {
        let next = max(1, (scopeGenerations[scopeID] ?? 0) &+ 1)
        scopeGenerations[scopeID] = next
        waiterJobs.compactMap { id, job in (job.waiters[id]?.scopeID == scopeID && (job.waiters[id]?.generation ?? next) < next) ? id : nil }
            .forEach { retireWaiter(id: $0, outcome: .stale) }
        return next
    }

    /// Call after cancelling the reader's outstanding requests. Scope IDs are
    /// unique to that reader and must not be reused after it detaches.
    public func endScope(_ scopeID: UUID) {
        for id in waiterJobs.keys.filter({ waiterJobs[$0]?.waiters[$0]?.scopeID == scopeID }) {
            retireWaiter(id: id, outcome: .cancelled)
        }
        scopeGenerations.removeValue(forKey: scopeID)
    }

    public func updatePriority(_ priority: MermaidRenderPriority, for key: MermaidCacheKey) {
        if let job = jobsByKey[key], !job.isRendering { job.priority = priority }
    }

    public func clearCaches(includeDisk: Bool = true) async {
        memoryCache.removeAll()
        memoryBytes = 0
        if includeDisk { await diskCache?.clear() }
    }

    public func invalidate() async {
        isInvalidated = true
        Array(waiterJobs.keys).forEach { retireWaiter(id: $0, outcome: .cancelled) }
        for job in jobsByKey.values {
            job.wasAborted = true
            job.task?.cancel()
            job.task = nil
        }
        jobsByKey.removeAll()
        scopeGenerations.removeAll()
        queuedJobs.removeAll()
        activeJob = nil
        await clearCaches(includeDisk: false)
        await renderer.invalidate()
    }

    private func fastOutcome(for r: MermaidSnapshotRequest, key: MermaidCacheKey) -> MermaidSnapshotOutcome? {
        if isInvalidated || Task.isCancelled { return .cancelled }
        if let scopeID = r.scopeID, r.generation < (scopeGenerations[scopeID] ?? 0) { return .stale }
        if let hit = lookupMemory(for: key) { return .snapshot(hit, fromCache: true) }
        return nil
    }

    private func drainQueue() {
        guard !isInvalidated, activeJob == nil else { return }
        while activeJob == nil && !queuedJobs.isEmpty {
            let idx = queuedJobs.indices.max {
                queuedJobs[$0].priority != queuedJobs[$1].priority
                    ? queuedJobs[$0].priority < queuedJobs[$1].priority
                    : queuedJobs[$0].sequence > queuedJobs[$1].sequence
            }!
            let job = queuedJobs.remove(at: idx)
            guard !job.wasAborted, jobsByKey[job.key] === job else { continue }
            guard pruneStale(in: job) else { jobsByKey.removeValue(forKey: job.key); continue }
            if let hit = lookupMemory(for: job.key) {
                jobsByKey.removeValue(forKey: job.key)
                resumeAll(in: job, outcome: .snapshot(hit, fromCache: true))
                continue
            }
            job.isRendering = true
            activeJob = job
            job.task = Task { @MainActor [weak self] in await self?.runRender(job) }
            return
        }
    }

    private func runRender(_ job: Job) async {
        let result = await renderer.render(source: job.request.source, theme: job.request.theme, targetWidth: job.request.targetWidth, scale: job.request.scale)
        if activeJob === job { activeJob = nil }
        job.task = nil
        if jobsByKey[job.key] === job { jobsByKey.removeValue(forKey: job.key) }
        guard !isInvalidated, !job.wasAborted, pruneStale(in: job) else { drainQueue(); return }
        switch result {
        case .success(let snap):
            storeMemory(snap, for: job.key)
            drainQueue()
            if let diskCache { await diskCache.store(snap, for: job.key) }
            resumeAll(in: job, outcome: .snapshot(snap, fromCache: false))
        case .failure(let reason):
            resumeAll(in: job, outcome: .fallbackToSource(source: job.request.source, reason: reason))
            drainQueue()
        }
    }

    private func retireWaiter(id: UUID, outcome: MermaidSnapshotOutcome) {
        guard let job = waiterJobs.removeValue(forKey: id), let entry = job.waiters.removeValue(forKey: id) else { return }
        entry.cont.resume(returning: outcome)
        guard job.waiters.isEmpty, jobsByKey[job.key] === job else { return }
        job.wasAborted = true
        jobsByKey.removeValue(forKey: job.key)
        job.task?.cancel()
        if !job.isRendering { queuedJobs.removeAll { $0 === job } }
    }

    private func pruneStale(in job: Job) -> Bool {
        for (id, w) in job.waiters where w.scopeID.map({ w.generation < (scopeGenerations[$0] ?? 0) }) ?? false {
            waiterJobs.removeValue(forKey: id)
            job.waiters.removeValue(forKey: id)?.cont.resume(returning: .stale)
        }
        return !job.waiters.isEmpty
    }

    private func resumeAll(in job: Job, outcome: MermaidSnapshotOutcome) {
        let pending = job.waiters
        job.waiters.removeAll()
        for (id, w) in pending {
            waiterJobs.removeValue(forKey: id)
            let stale = w.scopeID.map { w.generation < (scopeGenerations[$0] ?? 0) } ?? false
            w.cont.resume(returning: stale ? .stale : outcome)
        }
    }

    private func validate(_ r: MermaidSnapshotRequest) -> MermaidFailureReason? {
        let bytes = r.source.utf8.count
        if bytes > configuration.maxSourceBytes { return .sourceTooLarge(actualBytes: bytes, maxBytes: configuration.maxSourceBytes) }
        guard !r.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .emptySource }
        guard r.targetWidth.isFinite, r.targetWidth >= 120, r.targetWidth <= 4_096,
              r.scale.isFinite, r.scale >= 1.0, r.scale <= 3.0 else { return .invalidDimensions }
        return nil
    }

    private func lookupMemory(for key: MermaidCacheKey) -> MermaidSnapshot? {
        guard var entry = memoryCache[key] else { return nil }
        memorySeq &+= 1
        entry.seq = memorySeq
        memoryCache[key] = entry
        return entry.snapshot
    }

    private func storeMemory(_ snap: MermaidSnapshot, for key: MermaidCacheKey) {
        let maxBytes = MermaidSnapshotConfiguration.maxMemoryBytes
        let cost = snap.memoryBytes
        guard configuration.maxMemoryEntries > 0, cost > 0, cost <= maxBytes else { return }
        if let old = memoryCache.removeValue(forKey: key) { memoryBytes = max(0, memoryBytes - old.bytes) }
        memorySeq &+= 1
        memoryCache[key] = (snap, cost, memorySeq)
        memoryBytes += cost
        if memoryCache.count > configuration.maxMemoryEntries || memoryBytes > maxBytes {
            for (k, v) in memoryCache.filter({ $0.key != key }).sorted(by: { ($0.value.seq, $0.key.digest) < ($1.value.seq, $1.key.digest) })
                where memoryCache.count > configuration.maxMemoryEntries || memoryBytes > maxBytes {
                memoryCache.removeValue(forKey: k)
                memoryBytes = max(0, memoryBytes - v.bytes)
            }
        }
    }
}
