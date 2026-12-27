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

    private struct ActiveScan {
        let task: Task<Result<LibrarySnapshot, LibraryScanError>, Never>
        let dirtyPaths: Set<String>?
        let isReplacement: Bool
    }

    private struct LibraryMonitorState {
        var library: LibraryRecord
        var normalizedExclusions: [String]
        let generation = UUID()
        var watchedRootPath: String?
        var watchedRootIdentity: FilesystemIdentity?
        var watcher: (any LibraryObservation)?
        var currentSnapshot: LibrarySnapshot?
        var pendingColdStartBaseline: LibraryBaseline?
        var unavailableError: LibraryScanError?
        var latestEvent: (sequence: UInt64, event: LibraryChangeEvent)?
        var activeScan: ActiveScan?
        var debounceTask: Task<Void, Never>?
        var hasPendingEventRescan: Bool = false
        var pendingNeedsFullScan: Bool = false
        var pendingRequiresDiscovery = false
        var pendingDirtyPaths: Set<String> = []

        func stop() {
            debounceTask?.cancel()
            activeScan?.task.cancel()
            watcher?.stop()
        }

        mutating func stopWatcher() {
            watcher?.stop()
            watcher = nil
            watchedRootPath = nil
            watchedRootIdentity = nil
        }

        /// A nil scope forces a full hash, including when superseding an active full scan.
        mutating func takePendingPaths(forceFullHash: Bool = false) -> Set<String>? {
            defer {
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
            state.stop()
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
        states[library.id]?.stop()
        var state = LibraryMonitorState(
            library: library,
            normalizedExclusions: LibraryFileSystem.normalizedExclusions(library.exclusions)
        )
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
        state.currentSnapshot = existing.currentSnapshot
        state.pendingColdStartBaseline = existing.pendingColdStartBaseline ?? (existing.currentSnapshot == nil ? baseline : nil)
        state.unavailableError = existing.unavailableError
        state.latestEvent = existing.latestEvent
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
        let rootChanged = newCanonicalRoot != oldCanonicalRoot
        let exclusionsChanged = newExclusions != existing.normalizedExclusions

        if rootChanged || exclusionsChanged {
            return await reconnectLibrary(updatedLibrary, baseline: baseline)
        }

        existing.library = updatedLibrary
        states[updatedLibrary.id] = existing
        if let snapshot = existing.currentSnapshot {
            return .success(LibraryScanOutcome(snapshot: snapshot, reconciliation: .empty(libraryID: updatedLibrary.id)))
        }
        return await rescan(libraryID: updatedLibrary.id, forceFullHash: true)
    }

    /// Stops monitoring a single library, cancelling any in-flight scan or debounce timer.
    public func stopMonitoring(libraryID: UUID) {
        guard let existing = states.removeValue(forKey: libraryID) else { return }
        existing.stop()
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
        generation: UUID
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

    private func scheduleDebouncedRescan(libraryID: UUID, generation: UUID) {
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

    private func runDebouncedRescanIfReady(libraryID: UUID, generation: UUID) async {
        guard var state = states[libraryID], state.generation == generation else { return }
        state.debounceTask = nil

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
            preScanEventIDForWatcher: nil,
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
        launchBaseline: LibraryBaseline? = nil
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        guard var state = states[libraryID], state.generation == expectedGeneration else {
            return .failure(.cancelled)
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
            await scanner.scanSnapshot(for: library, reusing: cache)
        }
        let isReplacement = if case .replacement = cache { true } else { false }
        state.activeScan = ActiveScan(task: scanTask, dirtyPaths: dirtyRelativePaths, isReplacement: isReplacement)
        states[libraryID] = state

        let scanResult = await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }

        guard var updatedState = states[libraryID], updatedState.activeScan?.task == scanTask else {
            return .failure(.cancelled)
        }
        updatedState.activeScan = nil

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
            finalResult = .failure(.cancelled)

        case .failure(let error):
            // Never interpret failed/unavailable scans as deletion; preserve prior snapshot & baseline.
            // Only tear down the observation when the library root itself is unavailable;
            // if a nested folder/file hit a transient permission error while the root stays valid,
            // keep watching so restoring permissions triggers automatic recovery.
            if !LibraryFileSystem.isDirectoryAvailable(updatedState.library.rootURL) {
                updatedState.stopWatcher()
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
                let shouldPublish = wasUnavailable || snapshot.prepareForPublication(after: previousSnapshot, changes: reconciliation)
                updatedState.currentSnapshot = snapshot
                states[libraryID] = updatedState

                if shouldPublish {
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
           postState.activeScan == nil {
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

        state.stopWatcher()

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
