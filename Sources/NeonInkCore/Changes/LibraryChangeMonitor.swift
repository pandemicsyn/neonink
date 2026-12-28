import Foundation
import os

/// Tuning parameters for `LibraryChangeMonitor`.
public struct LibraryChangeMonitorConfiguration: Equatable, Sendable {
    /// Debounce interval used to coalesce bursts of recursive filesystem events before rescanning.
    public var debounceInterval: Duration
    /// Latency hint (in seconds) supplied to macOS FSEvents.
    public var fsEventsLatency: TimeInterval
    /// Bounded chunk size (in bytes) for streaming SHA-256 content hashing.
    public var hashChunkSize: Int
    /// Maximum buffered events per subscriber `AsyncStream` to prevent unbounded memory growth.
    public var eventBufferLimit: Int

    public init(
        debounceInterval: Duration = .milliseconds(200),
        fsEventsLatency: TimeInterval = 0.05,
        hashChunkSize: Int = DocumentRevisionHasher.defaultChunkSize,
        eventBufferLimit: Int = 64
    ) {
        self.debounceInterval = debounceInterval
        self.fsEventsLatency = max(0.01, fsEventsLatency)
        self.hashChunkSize = max(1024, hashChunkSize)
        self.eventBufferLimit = max(1, eventBufferLimit)
    }
}

/// Asynchronous lifecycle and change events emitted by `LibraryChangeMonitor`.
public enum LibraryChangeEvent: Equatable, Sendable {
    /// Initial scan of a library with no prior saved baseline.
    /// Consumers (such as a review inbox) must treat these documents as baseline rather than new notifications.
    case baseline(LibrarySnapshot)

    /// Cold-start / launch rescan reconciled against persisted `LibraryBaseline` metadata.
    case coldStart(snapshot: LibrarySnapshot, reconciliation: LibraryReconciliation)

    /// Incremental update from debounced filesystem events, reconnect, exclusion update, or manual rescan.
    case updated(snapshot: LibrarySnapshot, reconciliation: LibraryReconciliation)

    /// Library root is unavailable or failed to scan.
    /// Never interpreted as deletion of documents; last known snapshot or baseline metadata is preserved.
    case unavailable(libraryID: UUID, error: LibraryScanError)

    /// Monitoring stopped for this library.
    case stopped(libraryID: UUID)

    public var libraryID: UUID {
        switch self {
        case .baseline(let snapshot):
            return snapshot.libraryID
        case .coldStart(let snapshot, _):
            return snapshot.libraryID
        case .updated(let snapshot, _):
            return snapshot.libraryID
        case .unavailable(let libraryID, _):
            return libraryID
        case .stopped(let libraryID):
            return libraryID
        }
    }

    public var snapshot: LibrarySnapshot? {
        switch self {
        case .baseline(let snapshot),
             .coldStart(let snapshot, _),
             .updated(let snapshot, _):
            return snapshot
        case .unavailable, .stopped:
            return nil
        }
    }

    public var reconciliation: LibraryReconciliation? {
        switch self {
        case .coldStart(_, let reconciliation),
             .updated(_, let reconciliation):
            return reconciliation
        case .baseline, .unavailable, .stopped:
            return nil
        }
    }
}

/// Multi-library asynchronous discovery, revision tracking, reconciliation, and recursive
/// monitoring actor. Performs all scanning, hashing, and event handling off the main thread.
public actor LibraryChangeMonitor {
    public let configuration: LibraryChangeMonitorConfiguration

    private let scanner: LibrarySnapshotScanner
    private let eventSource: (any LibraryEventSource)?
    private let deliverLiveEvents: Bool
    private var states: [UUID: LibraryMonitorState] = [:]
    private var subscribers: [UUID: LibraryChangeSubscription] = [:]
    private var nextEventSequence: UInt64 = 0

    private struct ActiveScan {
        let task: Task<LibrarySnapshotScanner.ScanAttempt, Never>
        let dirtyPaths: Set<String>?
        let isReplacement: Bool
    }

    private struct LibraryMonitorState {
        var library: LibraryRecord
        var normalizedExclusions: [String]
        let session = LibraryChangeSession()
        var generation: UUID { session.id }
        var nextVersion: LibraryChangeVersion {
            LibraryChangeVersion(sessionID: generation, number: (latestEvent?.update.version.number ?? 0) &+ 1)
        }

        var observationID: UUID?
        var watchedRootPath: String?
        var watchedRootIdentity: FilesystemIdentity?
        var watcher: (any LibraryObservation)?
        var currentSnapshot: LibrarySnapshot?
        var pendingColdStartBaseline: LibraryBaseline?
        var unavailableError: LibraryScanError?
        var unavailableRoot: LibraryRootIdentity?
        var failedRead: LibrarySnapshotScanner.FailedRead?
        var nextUnwatchedScan: ContinuousClock.Instant?
        var latestEvent: (sequence: UInt64, update: LibraryChangeUpdate)?
        var retryTask: Task<Void, Never>?
        var retryDelay: Duration = .milliseconds(500)
        var activeScan: ActiveScan?
        var burst = EventBurst()
        var debounceTask: Task<Void, Never>?
        var hasPendingEventRescan: Bool = false
        var pendingNeedsFullScan: Bool = false
        var pendingRequiresDiscovery = false
        var pendingDirtyPaths: Set<String> = []

        func stop() {
            session.invalidate()
            retryTask?.cancel()
            debounceTask?.cancel()
            activeScan?.task.cancel()
            watcher?.stop()
        }

        mutating func stopWatcher() {
            watcher?.stop()
            watcher = nil
            observationID = nil
            watchedRootPath = nil
            watchedRootIdentity = nil
        }

        /// A nil scope forces a full hash, including when superseding an active full scan.
        mutating func takePendingPaths(forceFullHash: Bool = false) -> Set<String>? {
            defer {
                burst = EventBurst()
                hasPendingEventRescan = false
                pendingNeedsFullScan = false
                pendingDirtyPaths.removeAll()
            }
            guard !forceFullHash, !pendingNeedsFullScan, unavailableError == nil, watcher != nil else { return nil }
            if let activeScan {
                guard let paths = activeScan.dirtyPaths else { return nil }
                pendingDirtyPaths.formUnion(paths)
            }
            return pendingDirtyPaths
        }
    }

    /// Keep trailing debounce for short bursts, but stop moving the timer after four intervals.
    struct EventBurst {
        private var limit: ContinuousClock.Instant?
        private(set) var deadline: ContinuousClock.Instant?

        mutating func schedule(at now: ContinuousClock.Instant, interval: Duration) -> ContinuousClock.Instant? {
            let cap = limit ?? now + interval * 4
            limit = cap
            let next = min(now + interval, cap)
            guard deadline != next else { return nil }
            deadline = next
            return next
        }
    }

    public init(configuration: LibraryChangeMonitorConfiguration = LibraryChangeMonitorConfiguration()) {
        self.init(configuration: configuration, eventSource: defaultLibraryEventSource(configuration: configuration))
    }

    /// Pass nil for explicit rescans only, for example when refreshing on app activation.
    public init(
        configuration: LibraryChangeMonitorConfiguration = LibraryChangeMonitorConfiguration(),
        eventSource: (any LibraryEventSource)?
    ) {
        self.configuration = configuration
        self.scanner = LibrarySnapshotScanner(chunkSize: configuration.hashChunkSize)
        self.eventSource = eventSource
        self.deliverLiveEvents = true
    }

    init(
        configuration: LibraryChangeMonitorConfiguration = LibraryChangeMonitorConfiguration(),
        scanner: LibrarySnapshotScanner,
        eventSource: (any LibraryEventSource)? = nil,
        deliverLiveEvents: Bool = true
    ) {
        self.configuration = configuration
        self.eventSource = eventSource ?? defaultLibraryEventSource(configuration: configuration)
        self.scanner = scanner
        self.deliverLiveEvents = deliverLiveEvents
    }

    deinit {
        for state in states.values {
            state.stop()
        }
        for subscriber in subscribers.values {
            subscriber.wake.finish()
        }
    }

    // MARK: - Event Streams

    /// Versioned delivery for consumers that can reject a publication. Resolve each
    /// update against the last accepted snapshot, including after a reconnect.
    public func updates(for libraryID: UUID? = nil, replayLatest: Bool = true) -> AsyncStream<LibraryChangeUpdate> {
        makeStream(libraryFilter: libraryID, replayLatest: replayLatest) { $0 }
    }

    /// Compatibility stream for consumers that apply every event in order. A late
    /// subscriber receives current inventories, never an incremental rename replay.
    public func events(replayLatest: Bool = true) -> AsyncStream<LibraryChangeEvent> {
        makeEventStream(libraryFilter: nil, replayLatest: replayLatest)
    }

    public func events(for libraryID: UUID, replayLatest: Bool = true) -> AsyncStream<LibraryChangeEvent> {
        makeEventStream(libraryFilter: libraryID, replayLatest: replayLatest)
    }

    private func makeEventStream(libraryFilter: UUID?, replayLatest: Bool) -> AsyncStream<LibraryChangeEvent> {
        // A non-replaying subscriber starts at the currently published revision.
        let initial = replayLatest ? [:] : states.compactMapValues { state in
            libraryFilter == nil || libraryFilter == state.library.id ? state.currentSnapshot : nil
        }
        let delivered = OSAllocatedUnfairLock(initialState: initial)
        return makeStream(libraryFilter: libraryFilter, replayLatest: replayLatest) { update in
            let previous = delivered.withLock { $0[update.libraryID] }
            guard let event = await update.event(after: previous) else { return nil }
            if let snapshot = event.snapshot {
                guard update.isCurrentSession else { return nil }
                delivered.withLock { $0[update.libraryID] = snapshot }
            } else if case .stopped = event {
                delivered.withLock { $0[update.libraryID] = nil }
            }
            return event
        }
    }

    private func makeStream<Output: Sendable>(
        libraryFilter: UUID?, replayLatest: Bool,
        transform: @escaping @Sendable (LibraryChangeUpdate) async -> Output?
    ) -> AsyncStream<Output> {
        let id = UUID()
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscriber = LibraryChangeSubscription(libraryFilter: libraryFilter, limit: configuration.eventBufferLimit, wake: wake)
        wake.onTermination = { [weak self] _ in
            Task { [weak self] in await self?.removeSubscriber(id: id) }
        }
        if replayLatest {
            let latest = states.values.compactMap(\.latestEvent).sorted { $0.sequence < $1.sequence }
            for entry in latest {
                var replay = entry.update
                replay.isRecovery = true
                _ = subscriber.send(replay)
            }
        }
        subscribers[id] = subscriber
        return subscriber.stream(wakes: wakes, transform: transform)
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    var subscriberCountForTesting: Int { subscribers.count }

    func retryNowForTesting(libraryID: UUID, now: ContinuousClock.Instant = .now) async {
        guard let state = states[libraryID], let pending = state.retryTask else { return }
        pending.cancel()
        await retry(libraryID: libraryID, generation: state.generation, now: now)
    }

    private func emit(
        _ event: LibraryChangeEvent, predecessor: LibraryChangeVersion? = nil,
        coldStartBaseline: LibraryBaseline? = nil, usedRevisionCache: Bool = false
    ) {
        let id = event.libraryID
        guard var state = states[id] else { return }
        var update = LibraryChangeUpdate(
            version: state.nextVersion, predecessor: predecessor, change: event, session: state.session,
            rootPath: state.library.rootPath, rootIdentity: state.library.rootIdentity, exclusions: state.normalizedExclusions
        )
        nextEventSequence &+= 1
        state.latestEvent = (sequence: nextEventSequence, update: update)
        // Share the original checkpoint only until delivery. Replays use the
        // subscriber's checkpoint and need not retain an entire second inventory.
        update.coldStartBaseline = coldStartBaseline
        for subscriber in subscribers.values {
            if subscriber.send(update), usedRevisionCache {
                // A dropped incremental scan needs fresh hashes. A full scan already
                // verifies the inventory, even when its own delivery overflows.
                state.pendingNeedsFullScan = true
                state.hasPendingEventRescan = true
            }
        }
        states[id] = state
    }

    // MARK: - State Queries

    public func snapshot(for libraryID: UUID) -> LibrarySnapshot? {
        states[libraryID]?.currentSnapshot
    }

    /// Returns the latest persistable `LibraryBaseline` for a monitored library (either derived
    /// from its current snapshot or the preserved cold-start baseline if it has not yet come online).
    public func baseline(for libraryID: UUID) -> LibraryBaseline? {
        guard let state = states[libraryID] else { return nil }
        if let snapshot = state.currentSnapshot {
            return snapshot.baseline
        }
        return state.pendingColdStartBaseline
    }

    public func isMonitoring(libraryID: UUID) -> Bool {
        states[libraryID] != nil
    }

    public func unavailableError(for libraryID: UUID) -> LibraryScanError? {
        states[libraryID]?.unavailableError
    }

    // MARK: - Lifecycle & Monitoring

    /// Begins monitoring `library` and runs an initial asynchronous scan.
    /// - Parameters:
    ///   - library: Library configuration (root path, exclusions, ID).
    ///   - baseline: Optional persisted cold-start metadata. When provided, the first successful
    ///               scan reconciles against `baseline` and emits `.coldStart`; when `nil`, the
    ///               first successful scan emits `.baseline`.
    @discardableResult
    public func startMonitoring(
        _ library: LibraryRecord,
        baseline: LibraryBaseline? = nil
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        let previous = states[library.id]
        previous?.stop()
        var state = LibraryMonitorState(
            library: library,
            normalizedExclusions: LibraryFileSystem.normalizedExclusions(library.exclusions)
        )
        state.library.rootIdentity = library.rootIdentity ?? previous?.library.rootIdentity
        state.pendingColdStartBaseline = baseline
        states[library.id] = state

        let preScanEventID = eventSource?.currentEventID()
        return await executeScan(
            libraryID: library.id,
            expectedGeneration: state.generation,
            dirtyRelativePaths: nil,
            preScanEventIDForWatcher: preScanEventID,
            alwaysEmitUnavailable: true,
            launchBaseline: baseline
        )
    }

    /// A second caller can arrive after launch registered a library but before
    /// its first snapshot reached the app. Never replay the cold baseline twice.
    @discardableResult
    package func startOrRefresh(
        _ library: LibraryRecord, baseline: LibraryBaseline?, forLaunch: Bool = false
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard let existing = states[library.id] else { return await startMonitoring(library, baseline: baseline) }
        if let previous = existing.library.rootIdentity, let approved = library.rootIdentity, !previous.matches(approved) {
            return await startMonitoring(library, baseline: nil)
        }
        guard existing.library.rootPath == library.rootPath, existing.library.rootIdentity == library.rootIdentity,
              existing.library.exclusions == library.exclusions else {
            return await reconnectLibrary(library, baseline: baseline)
        }
        if forLaunch, let current = existing.currentSnapshot, existing.unavailableError == nil {
            return .success(LibraryScanOutcome(snapshot: current, reconciliation: .empty(libraryID: library.id)))
        }
        return await rescan(libraryID: library.id, forceFullHash: true)
    }

    /// Convenience helper for cold-start launch across multiple libraries concurrently.
    @discardableResult
    public func startMonitoringLibraries(
        _ libraries: [LibraryRecord],
        baselines: [UUID: LibraryBaseline] = [:]
    ) async -> [UUID: Result<LibraryScanOutcome, LibraryScanError>] {
        var results: [UUID: Result<LibraryScanOutcome, LibraryScanError>] = [:]
        await withTaskGroup(of: (UUID, Result<LibraryScanOutcome, LibraryScanError>).self) { group in
            for library in libraries {
                let baseline = baselines[library.id]
                group.addTask {
                    let outcome = await self.startOrRefresh(library, baseline: baseline, forLaunch: true)
                    return (library.id, outcome)
                }
            }
            for await (libraryID, outcome) in group {
                results[libraryID] = outcome
            }
        }
        return results
    }

    /// Rehash all monitored libraries on resume, including previously unavailable roots.
    /// Results include only attempted scans. Cancellation stops the loop, and libraries
    /// removed before their turn are skipped.
    @discardableResult
    public func rescanAll() async -> [UUID: Result<LibraryScanOutcome, LibraryScanError>] {
        var results: [UUID: Result<LibraryScanOutcome, LibraryScanError>] = [:]
        for id in Array(states.keys) {
            guard !Task.isCancelled else { break }
            guard states[id] != nil else { continue }
            results[id] = await rescan(libraryID: id)
        }
        return results
    }

    /// Triggers an immediate rescan of a monitored library (e.g. on app launch/resume or user refresh).
    @discardableResult
    public func rescan(
        libraryID: UUID,
        forceFullHash: Bool = true,
        dirtyRelativePaths: Set<String> = []
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        await rescan(libraryID: libraryID, forceFullHash: forceFullHash, dirtyRelativePaths: dirtyRelativePaths, allowReplacement: false)
    }

    package func reconcileEditorSave(
        libraryID: UUID, dirtyRelativePaths: Set<String>
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        await rescan(libraryID: libraryID, forceFullHash: false, dirtyRelativePaths: dirtyRelativePaths, allowReplacement: true)
    }

    private func rescan(
        libraryID: UUID, forceFullHash: Bool, dirtyRelativePaths: Set<String>, allowReplacement: Bool
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var state = states[libraryID] else {
            return .failure(.folderUnavailable("Library \(libraryID.uuidString) is not monitored."))
        }

        var effectiveDirtyPaths = state.takePendingPaths(forceFullHash: forceFullHash)
        effectiveDirtyPaths?.formUnion(dirtyRelativePaths)

        let canReplace = allowReplacement && (state.activeScan?.isReplacement ?? true)
        state.debounceTask?.cancel()
        state.debounceTask = nil
        state.activeScan?.task.cancel()
        let generation = state.generation
        states[libraryID] = state

        let preScanEventID = state.watcher == nil ? eventSource?.currentEventID() : nil
        return await executeScan(
            libraryID: libraryID,
            expectedGeneration: generation,
            dirtyRelativePaths: effectiveDirtyPaths,
            allowReplacement: canReplace,
            preScanEventIDForWatcher: preScanEventID,
            alwaysEmitUnavailable: true
        )
    }

    /// Reconnects a library (e.g. after moving or remounting its folder), preserving any previously
    /// known snapshot or cold-start baseline so reconnection reconciles cleanly without false deletions.
    @discardableResult
    public func reconnectLibrary(
        _ updatedLibrary: LibraryRecord,
        baseline: LibraryBaseline? = nil
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard let existing = states[updatedLibrary.id] else {
            return await startMonitoring(updatedLibrary, baseline: baseline)
        }
        existing.stop()
        // Carry only the last known result across generations. A full scan replaces all queued work.
        var state = LibraryMonitorState(
            library: updatedLibrary,
            normalizedExclusions: LibraryFileSystem.normalizedExclusions(updatedLibrary.exclusions)
        )
        // Reconnect can follow the same directory to a new location. A different
        // root needs a fresh registration after the app's replacement guard.
        state.library.rootIdentity = existing.library.rootIdentity ?? updatedLibrary.rootIdentity
        state.currentSnapshot = existing.currentSnapshot
        state.pendingColdStartBaseline = existing.pendingColdStartBaseline ?? (existing.currentSnapshot == nil ? baseline : nil)
        state.unavailableError = existing.unavailableError
        states[updatedLibrary.id] = state

        return await executeScan(
            libraryID: updatedLibrary.id,
            expectedGeneration: state.generation,
            dirtyRelativePaths: nil,
            preScanEventIDForWatcher: eventSource?.currentEventID(),
            alwaysEmitUnavailable: true
        )
    }

    /// Updates a monitored library's metadata (such as exclusions or root path).
    /// Restarts monitoring and rescans if `rootPath` or `exclusions` changed.
    @discardableResult
    public func updateLibrary(
        _ updatedLibrary: LibraryRecord, baseline: LibraryBaseline? = nil
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var existing = states[updatedLibrary.id] else {
            return await startMonitoring(updatedLibrary, baseline: baseline)
        }

        let newCanonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: updatedLibrary.rootURL).path
        let oldCanonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: existing.library.rootURL).path
        let newExclusions = LibraryFileSystem.normalizedExclusions(updatedLibrary.exclusions)
        let rootChanged = updatedLibrary.rootPath != existing.library.rootPath || newCanonicalRoot != oldCanonicalRoot
        let exclusionsChanged = newExclusions != existing.normalizedExclusions

        if rootChanged || exclusionsChanged || existing.unavailableError != nil
            || verifiedRoot(for: existing.library) == nil {
            return await reconnectLibrary(updatedLibrary, baseline: baseline)
        }

        let identity = existing.library.rootIdentity
        existing.library = updatedLibrary
        existing.library.rootIdentity = identity
        states[updatedLibrary.id] = existing
        if let snapshot = existing.currentSnapshot {
            return .success(LibraryScanOutcome(snapshot: snapshot, reconciliation: .empty(libraryID: updatedLibrary.id)))
        }
        return await rescan(libraryID: updatedLibrary.id, forceFullHash: true)
    }

    /// Stops monitoring a single library, cancelling any in-flight scan or debounce timer.
    public func stopMonitoring(libraryID: UUID) {
        guard let existing = states[libraryID] else { return }
        existing.stop()
        emit(.stopped(libraryID: libraryID))
        states[libraryID] = nil
    }

    /// Stops monitoring all libraries without terminating subscriber streams.
    public func stopAll() {
        let libraryIDs = Array(states.keys)
        for libraryID in libraryIDs {
            stopMonitoring(libraryID: libraryID)
        }
    }

    /// Stops all libraries and finishes all active subscriber `AsyncStream`s.
    public func shutdown() {
        stopAll()
        let activeSubscribers = subscribers.values
        subscribers.removeAll()
        for subscriber in activeSubscribers {
            subscriber.wake.finish()
        }
    }

    // MARK: - Event Handling & Debouncing

    func ingestForTesting(
        libraryID: UUID,
        classify: (String, [String]) -> LibraryInvalidation
    ) {
        guard let state = states[libraryID], let root = state.watchedRootPath else { return }
        guard let observationID = state.observationID else { return }
        handleInvalidation(classify(root, state.normalizedExclusions), libraryID: libraryID, observationID: observationID)
    }

    private func handleInvalidation(
        _ disposition: LibraryInvalidation,
        libraryID: UUID,
        observationID: UUID
    ) {
        guard var state = states[libraryID], state.observationID == observationID else { return }

        switch disposition {
        case .ignore:
            return
        case .rescanPaths(let paths):
            state.pendingDirtyPaths.formUnion(paths)
            state.hasPendingEventRescan = true
        case .fullRescan(let rootChanged):
            state.pendingNeedsFullScan = true
            state.hasPendingEventRescan = true
            if rootChanged {
                // FSEvents can keep reporting the moved inode under its old path.
                // Ignore even callbacks already enqueued by the retiring stream.
                state.stopWatcher()
            }
        }

        states[libraryID] = state
        scheduleDebouncedRescan(libraryID: libraryID, generation: state.generation)
    }

    private func scheduleDebouncedRescan(libraryID: UUID, generation: UUID) {
        guard var state = states[libraryID], state.generation == generation else { return }
        guard let deadline = state.burst.schedule(at: .now, interval: configuration.debounceInterval) else { return }
        state.debounceTask?.cancel()
        state.debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.runDebouncedRescanIfReady(libraryID: libraryID, generation: generation)
        }
        states[libraryID] = state
    }

    private func runDebouncedRescanIfReady(libraryID: UUID, generation: UUID) async {
        guard var state = states[libraryID], state.generation == generation else { return }
        guard !Task.isCancelled else { return }
        state.debounceTask = nil
        state.burst = EventBurst()

        // The active scan reschedules pending events when it completes.
        guard state.hasPendingEventRescan, state.activeScan == nil else {
            states[libraryID] = state
            return
        }

        let dirtyPaths = state.takePendingPaths()
        states[libraryID] = state

        _ = await executeScan(
            libraryID: libraryID,
            expectedGeneration: generation,
            dirtyRelativePaths: dirtyPaths,
            allowReplacement: true,
            preScanEventIDForWatcher: state.watcher == nil ? eventSource?.currentEventID() : nil,
            alwaysEmitUnavailable: false
        )
    }

    // MARK: - Core Scan Execution

    private func executeScan(
        libraryID: UUID,
        expectedGeneration: UUID,
        dirtyRelativePaths: Set<String>?,
        allowReplacement: Bool = false,
        preScanEventIDForWatcher: UInt64?,
        alwaysEmitUnavailable: Bool,
        launchBaseline: LibraryBaseline? = nil,
        isUnwatchedPoll: Bool = false
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var state = states[libraryID], state.generation == expectedGeneration else {
            return .failure(.cancelled)
        }

        state.retryTask?.cancel()
        state.retryTask = nil
        if state.library.rootIdentity == nil {
            state.library.rootIdentity = try? ICloudDrive.withoutMaterializing {
                LibraryRootIdentity.captureInitialIdentity(for: state.library)
            }
        }
        let library = state.library
        let cache: LibrarySnapshotScanner.RevisionCache?
        if let launchBaseline {
            cache = .coldStart(launchBaseline)
        } else if let dirtyRelativePaths, let previous = state.currentSnapshot {
            if allowReplacement, !state.pendingRequiresDiscovery, !dirtyRelativePaths.isEmpty,
               state.watchedRootPath == previous.rootPath, let watchedRoot = state.watchedRootIdentity,
               watchedRoot == previous.scannedRootIdentity {
                cache = .replacement(previous, paths: dirtyRelativePaths)
            } else {
                cache = .live(previous, dirtyPaths: dirtyRelativePaths)
            }
        } else {
            // Explicit refresh, dropped events and error recovery always rehash.
            cache = nil
        }
        state.pendingRequiresDiscovery = false
        let scanTask = Task { [scanner] in
            await scanner.scanAttempt(for: library, reusing: cache, requiringRoot: library.rootIdentity)
        }
        let isReplacement = if case .replacement = cache { true } else { false }
        state.activeScan = ActiveScan(task: scanTask, dirtyPaths: dirtyRelativePaths, isReplacement: isReplacement)
        states[libraryID] = state

        let attempt = await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }

        guard var updatedState = states[libraryID], updatedState.activeScan?.task == scanTask else {
            return .failure(.cancelled)
        }
        updatedState.activeScan = nil
        let resubscribing = updatedState.watcher == nil || updatedState.nextUnwatchedScan != nil
        var scanResult = attempt.result
        if Task.isCancelled {
            scanResult = .failure(.cancelled)
        } else if cache != nil, updatedState.pendingNeedsFullScan, scanResult != .failure(.cancelled) {
            // Lost history invalidates this pass. Keep the caller waiting for the
            // full result, since a successful no-op won't send another event.
            updatedState.debounceTask?.cancel()
            updatedState.debounceTask = nil
            _ = updatedState.takePendingPaths(forceFullHash: true)
            states[libraryID] = updatedState
            return await executeScan(
                libraryID: libraryID, expectedGeneration: expectedGeneration, dirtyRelativePaths: nil,
                preScanEventIDForWatcher: updatedState.watcher == nil ? eventSource?.currentEventID() : nil,
                alwaysEmitUnavailable: alwaysEmitUnavailable
            )
        } else if case .success(var snapshot) = scanResult {
            if let root = verifyObservation(state: &updatedState, snapshot: snapshot, sinceEventID: preScanEventIDForWatcher,
                                            startIfNeeded: !isUnwatchedPoll) {
                snapshot.verifiedRootIdentity = root
                scanResult = .success(snapshot)
            } else {
                scanResult = .failure(.folderUnavailable(library.rootPath))
            }
        }

        let finalResult: Result<LibraryScanOutcome, LibraryScanError>

        switch scanResult {
        case .failure(.cancelled):
            // Preserve invalidation scope if this scan was cancelled without being superseded
            // so a subsequent incremental rescan cannot skip paths this scan needed to rehash.
            if let dirtyRelativePaths {
                // A cancelled structural refresh still needs discovery even with just one dirty path.
                updatedState.pendingRequiresDiscovery = !isReplacement
                updatedState.pendingDirtyPaths.formUnion(dirtyRelativePaths)
            } else {
                updatedState.pendingNeedsFullScan = true
            }
            states[libraryID] = updatedState
            scheduleRetry(libraryID: libraryID)
            finalResult = .failure(.cancelled)

        case .failure(let error):
            // Never interpret failed/unavailable scans as deletion; preserve prior snapshot & baseline.
            // Only tear down the observation when the library root itself is unavailable;
            // if a nested folder/file hit a transient permission error while the root stays valid,
            // keep watching so restoring permissions triggers automatic recovery.
            let live = try? ICloudDrive.withoutMaterializing { LibraryRootIdentity.capture(at: library.rootURL) }
            if live == nil || live?.filesystemIdentity != updatedState.watchedRootIdentity
                || live.map({ library.rootIdentity?.matches($0) == false }) == true {
                updatedState.stopWatcher()
            }
            // Require a full hash on recovery so no stale cache entry survives an error window.
            updatedState.pendingNeedsFullScan = true
            let reasonChanged = updatedState.unavailableError != error || updatedState.unavailableRoot != live
            updatedState.unavailableError = error
            updatedState.unavailableRoot = live
            updatedState.failedRead = attempt.failedRead
            states[libraryID] = updatedState

            if alwaysEmitUnavailable || reasonChanged {
                emit(.unavailable(libraryID: libraryID, error: error))
            }
            scheduleRetry(libraryID: libraryID)
            finalResult = .failure(error)

        case .success(var snapshot):
            let wasUnavailable = (updatedState.unavailableError != nil)
            updatedState.unavailableError = nil
            updatedState.unavailableRoot = nil
            updatedState.failedRead = nil
            // A failed stream start leaves no source of invalidations. Poll at a
            // slower cadence even if the stream never becomes available.
            updatedState.nextUnwatchedScan = updatedState.watcher == nil && eventSource != nil ? .now + .seconds(60) : nil
            if updatedState.watcher != nil { updatedState.retryDelay = .milliseconds(500) }
            snapshot.monitorVersion = updatedState.nextVersion

            if let previousSnapshot = updatedState.currentSnapshot {
                let reconciliation: LibraryReconciliation
                if !snapshot.pendingPaths.isEmpty || !snapshot.unlistedFolders.isEmpty {
                    let previous = LibraryBaseline(reconciling: previousSnapshot, with: snapshot)
                    snapshot.rememberCloudHistory(from: previous)
                    reconciliation = LibraryReconciler.reconcile(baseline: previous, current: snapshot)
                } else {
                    reconciliation = LibraryReconciler.reconcile(previous: previousSnapshot, current: snapshot)
                }
                let publish = updatedState.latestEvent == nil || (resubscribing && updatedState.watcher != nil)
                    || wasUnavailable || snapshot.prepareForPublication(after: previousSnapshot, changes: reconciliation)
                if !publish {
                    snapshot.monitorVersion = previousSnapshot.monitorVersion
                    // Replay the current inventory, never a historical delta after a no-op scan.
                    updatedState.latestEvent?.update.change = .baseline(snapshot)
                }
                updatedState.currentSnapshot = snapshot
                states[libraryID] = updatedState
                if publish {
                    emit(.updated(snapshot: snapshot, reconciliation: reconciliation),
                         predecessor: previousSnapshot.monitorVersion, usedRevisionCache: cache != nil)
                }
                finalResult = .success(
                    LibraryScanOutcome(snapshot: snapshot, reconciliation: reconciliation)
                )
            } else if let coldStartBaseline = updatedState.pendingColdStartBaseline {
                snapshot.rememberCloudHistory(from: coldStartBaseline)
                let reconciliation = LibraryReconciler.reconcile(
                    baseline: coldStartBaseline,
                    current: snapshot
                )
                updatedState.currentSnapshot = snapshot
                updatedState.pendingColdStartBaseline = nil
                states[libraryID] = updatedState

                emit(.coldStart(snapshot: snapshot, reconciliation: reconciliation),
                     coldStartBaseline: coldStartBaseline, usedRevisionCache: cache != nil)
                finalResult = .success(
                    LibraryScanOutcome(snapshot: snapshot, reconciliation: reconciliation)
                )
            } else {
                updatedState.currentSnapshot = snapshot
                states[libraryID] = updatedState

                emit(.baseline(snapshot))
                finalResult = .success(
                    LibraryScanOutcome(snapshot: snapshot, reconciliation: nil)
                )
            }
            if updatedState.watcher == nil { scheduleRetry(libraryID: libraryID) }
        }

        if let postState = states[libraryID],
           postState.generation == expectedGeneration,
           postState.hasPendingEventRescan,
           postState.activeScan == nil {
            scheduleDebouncedRescan(libraryID: libraryID, generation: expectedGeneration)
        }

        return finalResult
    }

    /// A missing volume, denied subtree, cancelled scan or failed stream start
    /// cannot rely on another callback. Retry with a capped backoff, without
    /// interrupting a newer scan or keeping the monitor alive during the wait.
    private func scheduleRetry(libraryID: UUID) {
        guard eventSource != nil, var state = states[libraryID], state.retryTask == nil else { return }
        let generation = state.generation
        let delay = state.retryDelay
        state.retryDelay = min(.seconds(30), delay * 2)
        state.retryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.retry(libraryID: libraryID, generation: generation)
        }
        states[libraryID] = state
    }

    private func retry(libraryID: UUID, generation: UUID, now: ContinuousClock.Instant = .now) async {
        guard !Task.isCancelled, let previous = states[libraryID], previous.generation == generation else { return }
        let stillUnreadable = if case .unreadable(let path) = previous.unavailableError {
            await scanner.stillUnreadable(at: path, in: previous.library, failedRead: previous.failedRead)
        } else { false }
        // A manual refresh, new event or reconnect can supersede the probe.
        guard !Task.isCancelled, var state = states[libraryID], state.generation == generation,
              state.retryTask == previous.retryTask, state.activeScan == nil else { return }
        state.retryTask = nil
        if stillUnreadable {
            states[libraryID] = state
            scheduleRetry(libraryID: libraryID)
            return
        }
        // A valid snapshot with only a missing watcher needs no discovery for
        // each failed attachment. Once attached, close the gap with fresh hashes.
        if state.watcher == nil, state.unavailableError == nil, !state.pendingNeedsFullScan, !state.hasPendingEventRescan,
           let deadline = state.nextUnwatchedScan, let snapshot = state.currentSnapshot,
           verifyObservation(state: &state, snapshot: snapshot, sinceEventID: eventSource?.currentEventID()) != nil,
           state.watcher == nil {
            states[libraryID] = state
            if now < deadline {
                scheduleRetry(libraryID: libraryID)
            } else {
                // The root was valid but attachment just failed. Verify it again
                // after polling without a second stream start on this retry.
                _ = await executeScan(
                    libraryID: libraryID, expectedGeneration: generation, dirtyRelativePaths: nil,
                    preScanEventIDForWatcher: nil, alwaysEmitUnavailable: false, isUnwatchedPoll: true
                )
            }
            return
        }
        state.debounceTask?.cancel()
        state.hasPendingEventRescan = true
        state.pendingNeedsFullScan = true
        states[libraryID] = state
        await runDebouncedRescanIfReady(libraryID: libraryID, generation: generation)
    }

    private func verifiedRoot(for library: LibraryRecord) -> LibraryRootIdentity? {
        guard let live = try? ICloudDrive.withoutMaterializing({ LibraryRootIdentity.capture(at: library.rootURL) }),
              library.rootIdentity?.matches(live) != false else { return nil }
        return live
    }

    private func verifyObservation(
        state: inout LibraryMonitorState, snapshot: LibrarySnapshot, sinceEventID: UInt64?, startIfNeeded: Bool = true
    ) -> LibraryRootIdentity? {
        let library = state.library
        let rootPath = snapshot.rootPath
        guard let live = verifiedRoot(for: library), live.filesystemIdentity == snapshot.scannedRootIdentity,
              LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path == rootPath else { return nil }
        state.library.rootIdentity = library.rootIdentity ?? live
        guard startIfNeeded, let eventSource else { return live }
        if state.watcher != nil, state.watchedRootPath == rootPath, state.watchedRootIdentity == live.filesystemIdentity {
            return live
        }

        state.stopWatcher()
        let observationID = UUID()
        let libraryID = library.id
        let watcher = eventSource.observe(
            rootPath: rootPath,
            libraryID: libraryID,
            normalizedExclusions: state.normalizedExclusions,
            sinceEventID: sinceEventID,
            onChange: { [weak self, deliverLiveEvents] invalidation in
                guard deliverLiveEvents else { return }
                Task { [weak self] in
                    await self?.handleInvalidation(invalidation, libraryID: libraryID, observationID: observationID)
                }
            }
        )
        // The path could have changed between the scanner's final check and subscription.
        guard verifiedRoot(for: state.library)?.filesystemIdentity == live.filesystemIdentity,
              LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path == rootPath else {
            watcher?.stop()
            return nil
        }
        if let watcher {
            state.watcher = watcher
            state.observationID = observationID
            state.watchedRootPath = rootPath
            state.watchedRootIdentity = live.filesystemIdentity
            if sinceEventID == nil {
                // This source cannot replay the interval between scan and subscription.
                state.pendingNeedsFullScan = true
                state.hasPendingEventRescan = true
            }
        }
        return live
    }
}
