import Foundation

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
    private var subscribers: [UUID: Subscriber] = [:]
    private var nextEventSequence: UInt64 = 0

    private struct Subscriber {
        let libraryFilter: UUID?
        let continuation: AsyncStream<LibraryChangeEvent>.Continuation
    }

    private struct LibraryMonitorState {
        var library: LibraryRecord
        var normalizedExclusions: [String]
        var generation: UInt64 = 0
        var activeScanID: UInt64 = 0
        var watchedRootPath: String?
        var watchedRootIdentity: FilesystemIdentity?
        var watcher: (any LibraryObservation)?
        var currentSnapshot: LibrarySnapshot?
        var pendingColdStartBaseline: LibraryBaseline?
        var unavailableError: LibraryScanError?
        var latestEvent: (sequence: UInt64, event: LibraryChangeEvent)?
        var isScanning: Bool = false
        var activeScanTask: Task<Result<LibrarySnapshot, LibraryScanError>, Never>?
        var activeScanNeedsFullScan: Bool = false
        var activeScanIsReplacement = false
        var activeScanDirtyPaths: Set<String> = []
        var debounceTask: Task<Void, Never>?
        var hasPendingEventRescan: Bool = false
        var pendingNeedsFullScan: Bool = false
        var pendingRequiresDiscovery = false
        var pendingDirtyPaths: Set<String> = []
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
        deliverLiveEvents: Bool = true
    ) {
        self.configuration = configuration
        self.eventSource = defaultLibraryEventSource(configuration: configuration)
        self.scanner = scanner
        self.deliverLiveEvents = deliverLiveEvents
    }

    deinit {
        for state in states.values {
            state.debounceTask?.cancel()
            state.activeScanTask?.cancel()
            state.watcher?.stop()
        }
        for subscriber in subscribers.values {
            subscriber.continuation.finish()
        }
    }

    // MARK: - Event Streams

    /// Subscribes to change events across all monitored libraries using bounded buffering.
    /// - Parameter replayLatest: When `true` (default), synchronously replays the latest emitted
    ///   state event (`.baseline`, `.coldStart`, `.updated`, or `.unavailable`) for each currently
    ///   monitored library so late subscribers never miss initial startup events.
    public func events(replayLatest: Bool = true) -> AsyncStream<LibraryChangeEvent> {
        makeEventStream(libraryFilter: nil, replayLatest: replayLatest)
    }

    /// Subscribes to change events for a single library using bounded buffering.
    /// - Parameters:
    ///   - libraryID: Library identifier to filter events for.
    ///   - replayLatest: When `true` (default), synchronously replays the latest emitted state
    ///     event for `libraryID` if monitoring has already produced one.
    public func events(
        for libraryID: UUID,
        replayLatest: Bool = true
    ) -> AsyncStream<LibraryChangeEvent> {
        makeEventStream(libraryFilter: libraryID, replayLatest: replayLatest)
    }

    private func makeEventStream(
        libraryFilter: UUID?,
        replayLatest: Bool
    ) -> AsyncStream<LibraryChangeEvent> {
        let replayEvents: [LibraryChangeEvent]
        if replayLatest {
            if let filter = libraryFilter {
                replayEvents = states[filter]?.latestEvent.map { [$0.event] } ?? []
            } else {
                replayEvents = states.values
                    .compactMap(\.latestEvent)
                    .sorted { $0.sequence < $1.sequence }
                    .map(\.event)
            }
        } else {
            replayEvents = []
        }

        let bufferLimit = max(configuration.eventBufferLimit, replayEvents.count)
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(bufferLimit)) { continuation in
            for event in replayEvents {
                continuation.yield(event)
            }
            subscribers[subscriberID] = Subscriber(
                libraryFilter: libraryFilter,
                continuation: continuation
            )
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeSubscriber(id: subscriberID)
                }
            }
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func emit(_ event: LibraryChangeEvent) {
        let eventLibraryID = event.libraryID
        if var state = states[eventLibraryID] {
            nextEventSequence &+= 1
            state.latestEvent = (sequence: nextEventSequence, event: event)
            states[eventLibraryID] = state
        }
        for subscriber in subscribers.values {
            if let filter = subscriber.libraryFilter, filter != eventLibraryID {
                continue
            }
            subscriber.continuation.yield(event)
        }
    }

    // MARK: - State Queries

    public func snapshot(for libraryID: UUID) -> LibrarySnapshot? {
        states[libraryID]?.currentSnapshot
    }

    public func allSnapshots() -> [UUID: LibrarySnapshot] {
        var result: [UUID: LibrarySnapshot] = [:]
        for (id, state) in states {
            if let snapshot = state.currentSnapshot {
                result[id] = snapshot
            }
        }
        return result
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
        let nextGeneration: UInt64
        if let existing = states[library.id] {
            existing.debounceTask?.cancel()
            existing.activeScanTask?.cancel()
            existing.watcher?.stop()
            nextGeneration = existing.generation &+ 1
        } else {
            nextGeneration = 1
        }

        var state = LibraryMonitorState(
            library: library,
            normalizedExclusions: LibraryFileSystem.normalizedExclusions(library.exclusions),
            generation: nextGeneration
        )
        state.pendingColdStartBaseline = baseline
        states[library.id] = state

        let preScanEventID = eventSource?.currentEventID()
        return await executeScan(
            libraryID: library.id,
            expectedGeneration: nextGeneration,
            dirtyRelativePaths: nil,
            preScanEventIDForWatcher: preScanEventID,
            alwaysEmitUnavailable: true,
            launchBaseline: baseline
        )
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
                    let outcome = await self.startMonitoring(library, baseline: baseline)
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

        let hadFullScan = state.pendingNeedsFullScan
            || (state.isScanning && state.activeScanNeedsFullScan)
            || state.unavailableError != nil
            || state.watcher == nil
        var preservedDirtyPaths = state.pendingDirtyPaths
        if state.isScanning && !state.activeScanNeedsFullScan {
            preservedDirtyPaths.formUnion(state.activeScanDirtyPaths)
        }
        preservedDirtyPaths.formUnion(dirtyRelativePaths)

        let canReplace = allowReplacement && (!state.isScanning || state.activeScanIsReplacement)
        state.debounceTask?.cancel()
        state.debounceTask = nil
        state.hasPendingEventRescan = false
        state.pendingNeedsFullScan = false
        state.pendingDirtyPaths.removeAll()
        state.activeScanTask?.cancel()
        state.activeScanNeedsFullScan = false
        state.activeScanIsReplacement = false
        state.activeScanDirtyPaths.removeAll()
        let generation = state.generation
        states[libraryID] = state

        let effectiveDirtyPaths: Set<String>? = (forceFullHash || hadFullScan) ? nil : preservedDirtyPaths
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
        if var existing = states[updatedLibrary.id] {
            existing.debounceTask?.cancel()
            existing.debounceTask = nil
            existing.activeScanTask?.cancel()
            existing.activeScanTask = nil
            existing.watcher?.stop()
            existing.watcher = nil
            existing.watchedRootPath = nil
            existing.watchedRootIdentity = nil
            existing.hasPendingEventRescan = false
            existing.pendingNeedsFullScan = false
            existing.pendingDirtyPaths.removeAll()
            existing.isScanning = false
            existing.activeScanNeedsFullScan = false
            existing.activeScanIsReplacement = false
            existing.activeScanDirtyPaths.removeAll()
            existing.generation &+= 1
            existing.library = updatedLibrary
            existing.normalizedExclusions = LibraryFileSystem.normalizedExclusions(updatedLibrary.exclusions)
            if existing.currentSnapshot == nil && existing.pendingColdStartBaseline == nil {
                existing.pendingColdStartBaseline = baseline
            }
            let generation = existing.generation
            states[updatedLibrary.id] = existing

            let preScanEventID = eventSource?.currentEventID()
            return await executeScan(
                libraryID: updatedLibrary.id,
                expectedGeneration: generation,
                dirtyRelativePaths: nil,
                preScanEventIDForWatcher: preScanEventID,
                alwaysEmitUnavailable: true
            )
        } else {
            return await startMonitoring(updatedLibrary, baseline: baseline)
        }
    }

    /// Updates a monitored library's metadata (such as exclusions or root path).
    /// Restarts monitoring and rescans if `rootPath` or `exclusions` changed.
    @discardableResult
    public func updateLibrary(
        _ updatedLibrary: LibraryRecord
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var existing = states[updatedLibrary.id] else {
            return await startMonitoring(updatedLibrary, baseline: nil)
        }

        let newCanonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: updatedLibrary.rootURL).path
        let oldCanonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: existing.library.rootURL).path
        let newExclusions = LibraryFileSystem.normalizedExclusions(updatedLibrary.exclusions)
        let rootChanged = newCanonicalRoot != oldCanonicalRoot
        let exclusionsChanged = newExclusions != existing.normalizedExclusions

        if rootChanged {
            return await reconnectLibrary(updatedLibrary)
        }

        existing.library = updatedLibrary
        existing.normalizedExclusions = newExclusions

        if !exclusionsChanged {
            states[updatedLibrary.id] = existing
            if let snapshot = existing.currentSnapshot {
                return .success(LibraryScanOutcome(snapshot: snapshot, reconciliation: .empty(libraryID: updatedLibrary.id)))
            }
            return await rescan(libraryID: updatedLibrary.id, forceFullHash: true)
        }

        // Exclusions changed: cancel pending work, restart watcher for the new generation,
        // and run a fresh full scan under the updated rules.
        existing.debounceTask?.cancel()
        existing.debounceTask = nil
        existing.activeScanTask?.cancel()
        existing.activeScanTask = nil
        existing.watcher?.stop()
        existing.watcher = nil
        existing.watchedRootPath = nil
        existing.watchedRootIdentity = nil
        existing.hasPendingEventRescan = false
        existing.pendingNeedsFullScan = false
        existing.pendingDirtyPaths.removeAll()
        existing.isScanning = false
        existing.activeScanNeedsFullScan = false
        existing.activeScanIsReplacement = false
        existing.activeScanDirtyPaths.removeAll()
        existing.generation &+= 1
        let generation = existing.generation
        states[updatedLibrary.id] = existing

        return await executeScan(
            libraryID: updatedLibrary.id,
            expectedGeneration: generation,
            dirtyRelativePaths: nil,
            preScanEventIDForWatcher: eventSource?.currentEventID(),
            alwaysEmitUnavailable: true
        )
    }

    /// Stops monitoring a single library, cancelling any in-flight scan or debounce timer.
    public func stopMonitoring(libraryID: UUID) {
        guard let existing = states.removeValue(forKey: libraryID) else { return }
        existing.debounceTask?.cancel()
        existing.activeScanTask?.cancel()
        existing.watcher?.stop()
        emit(.stopped(libraryID: libraryID))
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
            subscriber.continuation.finish()
        }
    }

    // MARK: - Event Handling & Debouncing

    func ingestForTesting(
        libraryID: UUID,
        classify: (String, [String]) -> LibraryInvalidation
    ) {
        guard let state = states[libraryID], let root = state.watchedRootPath else { return }
        handleInvalidation(classify(root, state.normalizedExclusions), libraryID: libraryID, generation: state.generation)
    }

    private func handleInvalidation(
        _ disposition: LibraryInvalidation,
        libraryID: UUID,
        generation: UInt64
    ) {
        guard var state = states[libraryID], state.generation == generation, state.watcher != nil else { return }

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
                // Force watcher re-validation/restart on root change.
                state.watchedRootIdentity = nil
            }
        }

        states[libraryID] = state
        scheduleDebouncedRescan(libraryID: libraryID, generation: generation)
    }

    private func scheduleDebouncedRescan(libraryID: UUID, generation: UInt64) {
        guard var state = states[libraryID], state.generation == generation else { return }
        state.debounceTask?.cancel()

        let delay = configuration.debounceInterval
        state.debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.runDebouncedRescanIfReady(libraryID: libraryID, generation: generation)
        }
        states[libraryID] = state
    }

    private func runDebouncedRescanIfReady(libraryID: UUID, generation: UInt64) async {
        guard var state = states[libraryID], state.generation == generation else { return }
        state.debounceTask = nil

        guard state.hasPendingEventRescan else {
            states[libraryID] = state
            return
        }

        if state.isScanning {
            // Leave `hasPendingEventRescan == true`; the active scan will re-schedule when it completes.
            states[libraryID] = state
            return
        }

        let needsFullScan = state.pendingNeedsFullScan
            || state.unavailableError != nil
            || state.watcher == nil
        let dirtyPaths = state.pendingDirtyPaths
        state.hasPendingEventRescan = false
        state.pendingNeedsFullScan = false
        state.pendingDirtyPaths.removeAll()
        states[libraryID] = state

        _ = await executeScan(
            libraryID: libraryID,
            expectedGeneration: generation,
            dirtyRelativePaths: needsFullScan ? nil : dirtyPaths,
            allowReplacement: true,
            preScanEventIDForWatcher: nil,
            alwaysEmitUnavailable: false
        )
    }

    // MARK: - Core Scan Execution

    private func executeScan(
        libraryID: UUID,
        expectedGeneration: UInt64,
        dirtyRelativePaths: Set<String>?,
        allowReplacement: Bool = false,
        preScanEventIDForWatcher: UInt64?,
        alwaysEmitUnavailable: Bool,
        launchBaseline: LibraryBaseline? = nil
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var state = states[libraryID], state.generation == expectedGeneration else {
            return .failure(.cancelled)
        }

        state.activeScanID &+= 1
        let myScanID = state.activeScanID
        let thisScanNeedsFullScan = (dirtyRelativePaths == nil)
        let thisScanDirtyPaths = dirtyRelativePaths ?? []
        state.isScanning = true
        state.activeScanNeedsFullScan = thisScanNeedsFullScan
        state.activeScanDirtyPaths = thisScanDirtyPaths

        let library = state.library
        state.activeScanIsReplacement = false
        let cache: LibrarySnapshotScanner.RevisionCache?
        if let launchBaseline {
            cache = .coldStart(launchBaseline)
        } else if let dirtyRelativePaths, let previous = state.currentSnapshot {
            if allowReplacement, !state.pendingRequiresDiscovery, dirtyRelativePaths.count == 1, let path = dirtyRelativePaths.first,
               state.watchedRootIdentity == previous.scannedRootIdentity {
                state.activeScanIsReplacement = true
                cache = .replacement(previous, path: path)
            } else {
                cache = .live(previous, dirtyPaths: dirtyRelativePaths)
            }
        } else {
            // Explicit refresh, dropped events and error recovery always rehash.
            cache = nil
        }
        let isReplacement = state.activeScanIsReplacement
        state.pendingRequiresDiscovery = false
        let scanTask = Task { [scanner] in
            await scanner.scanSnapshot(for: library, reusing: cache)
        }
        state.activeScanTask = scanTask
        states[libraryID] = state

        let scanResult = await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }

        guard var updatedState = states[libraryID], updatedState.generation == expectedGeneration else {
            return .failure(.cancelled)
        }

        let isStillActiveScan = (updatedState.activeScanID == myScanID)
        if isStillActiveScan {
            updatedState.isScanning = false
            updatedState.activeScanTask = nil
            updatedState.activeScanNeedsFullScan = false
            updatedState.activeScanIsReplacement = false
            updatedState.activeScanDirtyPaths.removeAll()
        } else {
            // A newer scan superseded this one; discard stale completion without mutating state.
            return .failure(.cancelled)
        }

        let finalResult: Result<LibraryScanOutcome, LibraryScanError>

        switch scanResult {
        case .failure(.cancelled):
            // Preserve invalidation scope if this scan was cancelled without being superseded
            // so a subsequent incremental rescan cannot skip paths this scan needed to rehash.
            if thisScanNeedsFullScan {
                updatedState.pendingNeedsFullScan = true
            } else {
                // A cancelled structural refresh still needs discovery even with just one dirty path.
                updatedState.pendingRequiresDiscovery = !isReplacement
                updatedState.pendingDirtyPaths.formUnion(thisScanDirtyPaths)
            }
            states[libraryID] = updatedState
            finalResult = .failure(.cancelled)

        case .failure(let error):
            // Never interpret failed/unavailable scans as deletion; preserve prior snapshot & baseline.
            // Only tear down the observation when the library root itself is unavailable;
            // if a nested folder/file hit a transient permission error while the root stays valid,
            // keep watching so restoring permissions triggers automatic recovery.
            if !LibraryFileSystem.isDirectoryAvailable(updatedState.library.rootURL) {
                updatedState.watcher?.stop()
                updatedState.watcher = nil
                updatedState.watchedRootPath = nil
                updatedState.watchedRootIdentity = nil
            }
            // Require a full hash on recovery so no stale cache entry survives an error window.
            updatedState.pendingNeedsFullScan = true
            let previousError = updatedState.unavailableError
            updatedState.unavailableError = error
            states[libraryID] = updatedState

            if alwaysEmitUnavailable || previousError != error {
                emit(.unavailable(libraryID: libraryID, error: error))
            }
            finalResult = .failure(error)

        case .success(var snapshot):
            let wasUnavailable = (updatedState.unavailableError != nil)
            updatedState.unavailableError = nil

            ensureWatcherActive(
                state: &updatedState,
                rootPath: snapshot.rootPath,
                rootIdentity: snapshot.scannedRootIdentity,
                sinceEventID: preScanEventIDForWatcher
            )

            if let previousSnapshot = updatedState.currentSnapshot {
                if !snapshot.pendingPaths.isEmpty || !snapshot.unlistedFolders.isEmpty { snapshot.rememberCloudHistory(from: previousSnapshot.baseline) }
                let reconciliation = LibraryReconciler.reconcile(
                    previous: previousSnapshot,
                    current: snapshot
                )
                updatedState.currentSnapshot = snapshot
                states[libraryID] = updatedState

                if reconciliation.hasChanges || wasUnavailable || !snapshot.hasSameItemInventory(as: previousSnapshot) {
                    emit(.updated(snapshot: snapshot, reconciliation: reconciliation))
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

                emit(.coldStart(snapshot: snapshot, reconciliation: reconciliation))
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
        }

        if let postState = states[libraryID],
           postState.generation == expectedGeneration,
           postState.hasPendingEventRescan,
           !postState.isScanning {
            scheduleDebouncedRescan(libraryID: libraryID, generation: expectedGeneration)
        }

        return finalResult
    }

    private func ensureWatcherActive(
        state: inout LibraryMonitorState,
        rootPath: String,
        rootIdentity: FilesystemIdentity?,
        sinceEventID: UInt64?
    ) {
        let needsRestart = state.watcher == nil
            || state.watchedRootPath != rootPath
            || (rootIdentity != nil && state.watchedRootIdentity != rootIdentity)

        guard needsRestart else { return }

        state.watcher?.stop()
        state.watcher = nil
        state.watchedRootPath = nil
        state.watchedRootIdentity = nil

        let libraryID = state.library.id
        let generation = state.generation

        if let watcher = eventSource?.observe(
            rootPath: rootPath,
            libraryID: libraryID,
            normalizedExclusions: state.normalizedExclusions,
            sinceEventID: sinceEventID,
            onChange: { [weak self, deliverLiveEvents] invalidation in
                guard deliverLiveEvents else { return }
                Task { [weak self] in
                    await self?.handleInvalidation(invalidation, libraryID: libraryID, generation: generation)
                }
            }
        ) {
            state.watcher = watcher
            state.watchedRootPath = rootPath
            state.watchedRootIdentity = rootIdentity
        }
    }
}
