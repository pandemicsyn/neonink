import Darwin
import Foundation

/// Cross-process wake monitor for `MCPReviewQueue`.
///
/// Combines a kernel vnode `DispatchSource` on the queue's `pending/` directory with a scoped
/// `DistributedNotificationCenter` observer so an open Neon Ink instance wakes up promptly
/// when another process submits a review request — even if no file inside any library changed.
///
/// `@unchecked Sendable` is safe because every mutable field (directory file descriptor,
/// dispatch source, notification observer token, debounce item, and stream continuation)
/// is strictly synchronized by `lock`.
public final class MCPReviewQueueMonitor: @unchecked Sendable {
    public let queue: MCPReviewQueue
    private let coalesceInterval: TimeInterval
    private let lock = NSLock()
    private let dispatchQueue: DispatchQueue

    private var directoryFD: Int32 = -1
    private var directorySource: DispatchSourceFileSystemObject?
    private var notificationObserver: (any NSObjectProtocol)?
    private var debounceWorkItem: DispatchWorkItem?
    private var continuation: AsyncStream<Void>.Continuation?
    private var isStopped: Bool = false

    public init(
        queue: MCPReviewQueue,
        coalesceInterval: TimeInterval = 0.02
    ) {
        self.queue = queue
        self.coalesceInterval = max(0, coalesceInterval)
        self.dispatchQueue = DispatchQueue(
            label: "com.neonink.mcp.review-queue-monitor.\(UUID().uuidString)",
            qos: .utility
        )
    }

    deinit {
        stop()
    }

    /// Starts observing cross-process queue submissions and returns a bounded coalescing wake stream.
    public func start() -> AsyncStream<Void> {
        try? queue.ensureQueueDirectoriesExist()

        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let shouldStart: Bool = lock.withLock {
                if isStopped {
                    return false
                }
                self.continuation = continuation
                return true
            }

            guard shouldStart else {
                continuation.finish()
                return
            }

            attachDirectoryWatcher()
            attachNotificationObserver()

            continuation.onTermination = { [weak self] _ in
                self?.stop()
            }
        }
    }

    /// Stops all filesystem and distributed notification observers and closes the wake stream.
    public func stop() {
        let handles: (
            source: DispatchSourceFileSystemObject?,
            fdToClose: Int32,
            observer: (any NSObjectProtocol)?,
            workItem: DispatchWorkItem?,
            continuation: AsyncStream<Void>.Continuation?
        ) = lock.withLock {
            isStopped = true
            let source = directorySource
            directorySource = nil
            // Only close fd directly if no active DispatchSource owns it via its cancel handler.
            let fdToClose = (source == nil) ? directoryFD : -1
            if source == nil {
                directoryFD = -1
            }
            let observer = notificationObserver
            notificationObserver = nil
            let workItem = debounceWorkItem
            debounceWorkItem = nil
            let cont = continuation
            continuation = nil
            return (source, fdToClose, observer, workItem, cont)
        }

        handles.workItem?.cancel()
        handles.source?.cancel()
        if handles.fdToClose >= 0 {
            _ = Darwin.close(handles.fdToClose)
        }
        if let observer = handles.observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        handles.continuation?.finish()
    }

    private func attachDirectoryWatcher() {
        let fd = Darwin.open(queue.pendingDirectoryURL.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .link, .delete],
            queue: dispatchQueue
        )

        source.setEventHandler { [weak self] in
            self?.scheduleSignal()
        }

        source.setCancelHandler { [weak self] in
            _ = Darwin.close(fd)
            self?.lock.withLock {
                if self?.directoryFD == fd {
                    self?.directoryFD = -1
                }
            }
        }

        let installed: Bool = lock.withLock {
            guard !isStopped, directorySource == nil else {
                return false
            }
            directoryFD = fd
            directorySource = source
            return true
        }

        if installed {
            source.resume()
        } else {
            source.cancel()
        }
    }

    private func attachNotificationObserver() {
        let name = queue.wakeNotificationName
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleSignal()
        }

        let installed: Bool = lock.withLock {
            guard !isStopped, notificationObserver == nil else {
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
        let workItem = DispatchWorkItem { [weak self] in
            self?.emitSignal()
        }

        let previousWorkItem: DispatchWorkItem? = lock.withLock {
            guard !isStopped else { return nil }
            let old = debounceWorkItem
            debounceWorkItem = workItem
            return old
        }

        previousWorkItem?.cancel()
        if interval <= 0 {
            dispatchQueue.async(execute: workItem)
        } else {
            dispatchQueue.asyncAfter(deadline: .now() + interval, execute: workItem)
        }
    }

    private func emitSignal() {
        let activeContinuation: AsyncStream<Void>.Continuation? = lock.withLock {
            guard !isStopped else { return nil }
            debounceWorkItem = nil
            return continuation
        }
        activeContinuation?.yield(())
    }
}
