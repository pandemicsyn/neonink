import Darwin
import Foundation

/// Cross-process wake monitor for `MCPReviewQueue`.
///
/// Combines a kernel vnode `DispatchSource` on the queue's `pending/` directory with a scoped
/// `DistributedNotificationCenter` observer so an open Neon Ink instance wakes up promptly
/// when another process submits a review request — even if no file inside any library changed.
///
/// `@unchecked Sendable` is safe because every mutable field (lifecycle state, active dispatch
/// source, notification observer token, debounce item/generation, and stream continuations)
/// is strictly synchronized by `lock`.
public final class MCPReviewQueueMonitor: @unchecked Sendable {
    private enum State {
        case idle
        case running
        case stopped
    }

    public let queue: MCPReviewQueue
    private let coalesceInterval: TimeInterval
    private let lock = NSLock()
    private let dispatchQueue: DispatchQueue
    private let beforeInstallDirectoryWatcherForTesting: (@Sendable () -> Void)?
    private let onOpenFileDescriptorForTesting: (@Sendable (Int32) -> Void)?
    private let onCloseFileDescriptorForTesting: (@Sendable (Int32, Int32) -> Void)?

    private var state: State = .idle
    private var directorySource: DispatchSourceFileSystemObject?
    private var notificationObserver: (any NSObjectProtocol)?
    private var debounceWorkItem: DispatchWorkItem?
    private var debounceGeneration: UInt64 = 0
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    public convenience init(
        queue: MCPReviewQueue,
        coalesceInterval: TimeInterval = 0.02
    ) {
        self.init(
            queue: queue,
            coalesceInterval: coalesceInterval,
            beforeInstallDirectoryWatcherForTesting: nil,
            onOpenFileDescriptorForTesting: nil,
            onCloseFileDescriptorForTesting: nil
        )
    }

    init(
        queue: MCPReviewQueue,
        coalesceInterval: TimeInterval = 0.02,
        beforeInstallDirectoryWatcherForTesting: (@Sendable () -> Void)? = nil,
        onOpenFileDescriptorForTesting: (@Sendable (Int32) -> Void)? = nil,
        onCloseFileDescriptorForTesting: (@Sendable (Int32, Int32) -> Void)? = nil
    ) {
        self.queue = queue
        self.coalesceInterval = max(0, coalesceInterval)
        self.dispatchQueue = DispatchQueue(
            label: "com.neonink.mcp.review-queue-monitor.\(UUID().uuidString)",
            qos: .utility
        )
        self.beforeInstallDirectoryWatcherForTesting = beforeInstallDirectoryWatcherForTesting
        self.onOpenFileDescriptorForTesting = onOpenFileDescriptorForTesting
        self.onCloseFileDescriptorForTesting = onCloseFileDescriptorForTesting
    }

    deinit {
        stop()
    }

    /// Starts observing cross-process queue submissions and returns a bounded coalescing wake stream.
    ///
    /// Calling `start()` more than once while running is idempotent with respect to OS watchers and
    /// observers: it attaches at most one directory `DispatchSource` and one notification observer,
    /// while delivering coalesced wake signals to all active returned streams. Once `stop()` has
    /// been called, subsequent `start()` calls return a finished stream without attaching resources.
    public func start() -> AsyncStream<Void> {
        let shouldPrepareDirectories = lock.withLock { state != .stopped }
        if shouldPrepareDirectories {
            try? queue.ensureQueueDirectoriesExist()
        }

        let streamID = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let decision: (active: Bool, shouldAttach: Bool) = lock.withLock {
                switch state {
                case .stopped:
                    return (false, false)
                case .idle:
                    state = .running
                    continuations[streamID] = continuation
                    return (true, true)
                case .running:
                    continuations[streamID] = continuation
                    return (true, directorySource == nil || notificationObserver == nil)
                }
            }

            guard decision.active else {
                continuation.finish()
                return
            }

            continuation.onTermination = { [weak self] _ in
                self?.handleContinuationTermination(id: streamID)
            }

            if decision.shouldAttach {
                attachDirectoryWatcher()
                attachNotificationObserver()
            }
        }
    }

    /// Stops all filesystem and distributed notification observers and closes active wake streams.
    ///
    /// Safe to call repeatedly or concurrently; each OS resource and file descriptor is released once.
    public func stop() {
        let handles: (
            source: DispatchSourceFileSystemObject?,
            observer: (any NSObjectProtocol)?,
            workItem: DispatchWorkItem?,
            continuations: [AsyncStream<Void>.Continuation]
        ) = lock.withLock {
            state = .stopped
            let source = directorySource
            directorySource = nil
            let observer = notificationObserver
            notificationObserver = nil
            let workItem = debounceWorkItem
            debounceWorkItem = nil
            let activeContinuations = Array(continuations.values)
            continuations.removeAll()
            return (source, observer, workItem, activeContinuations)
        }

        handles.workItem?.cancel()
        // `directorySource` is always activated under `lock` before becoming visible to `stop()`,
        // and its cancel handler is the sole owner responsible for closing the file descriptor.
        handles.source?.cancel()
        if let observer = handles.observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        for continuation in handles.continuations {
            continuation.finish()
        }
    }

    func drainDispatchQueueForTesting() {
        dispatchQueue.sync {}
    }

    private func handleContinuationTermination(id: UUID) {
        let shouldStop: Bool = lock.withLock {
            continuations.removeValue(forKey: id)
            return state == .running && continuations.isEmpty
        }
        if shouldStop {
            stop()
        }
    }

    private func attachDirectoryWatcher() {
        let shouldAttemptOpen = lock.withLock {
            state == .running && directorySource == nil
        }
        guard shouldAttemptOpen else { return }

        let fd = Darwin.open(queue.pendingDirectoryURL.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        onOpenFileDescriptorForTesting?(fd)

        beforeInstallDirectoryWatcherForTesting?()

        let onClose = onCloseFileDescriptorForTesting
        let installed: Bool = lock.withLock {
            guard state == .running, directorySource == nil else {
                return false
            }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .link, .delete],
                queue: dispatchQueue
            )

            source.setEventHandler { [weak self] in
                self?.scheduleSignal()
            }

            source.setCancelHandler {
                let result = Darwin.close(fd)
                onClose?(fd, result)
            }

            directorySource = source
            // Activate before releasing `lock` so `stop()` can never cancel a suspended source.
            source.activate()
            return true
        }

        if !installed {
            let result = Darwin.close(fd)
            onClose?(fd, result)
        }
    }

    private func attachNotificationObserver() {
        let shouldAttemptAttach = lock.withLock {
            state == .running && notificationObserver == nil
        }
        guard shouldAttemptAttach else { return }

        let name = queue.wakeNotificationName
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleSignal()
        }

        let installed: Bool = lock.withLock {
            guard state == .running, notificationObserver == nil else {
                return false
            }
            notificationObserver = observer
            return true
        }

        if !installed {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    private func scheduleSignal() {
        let interval = coalesceInterval
        let transition: (scheduled: DispatchWorkItem?, previous: DispatchWorkItem?) = lock.withLock {
            guard state == .running else { return (nil, nil) }
            debounceGeneration &+= 1
            let generation = debounceGeneration
            let workItem = DispatchWorkItem { [weak self] in
                self?.emitSignal(generation: generation)
            }
            let old = debounceWorkItem
            debounceWorkItem = workItem
            return (workItem, old)
        }

        transition.previous?.cancel()
        guard let workItem = transition.scheduled else { return }

        if interval <= 0 {
            dispatchQueue.async(execute: workItem)
        } else {
            dispatchQueue.asyncAfter(deadline: .now() + interval, execute: workItem)
        }
    }

    private func emitSignal(generation: UInt64) {
        let activeContinuations: [AsyncStream<Void>.Continuation] = lock.withLock {
            guard state == .running else { return [] }
            if debounceGeneration == generation {
                debounceWorkItem = nil
            }
            return Array(continuations.values)
        }
        for continuation in activeContinuations {
            continuation.yield(())
        }
    }
}
