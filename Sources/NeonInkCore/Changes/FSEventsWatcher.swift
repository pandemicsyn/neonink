#if os(macOS)
    import CoreServices
    import Darwin
    import Foundation

    /// Raw macOS FSEvents notification delivered on a background serial queue.
    package struct RawFileSystemEvent: Equatable, Sendable {
        package let path: String
        package let flags: UInt32
        let eventID: UInt64
    }

    struct FSEventsSource: LibraryEventSource {
        let latency: TimeInterval

        func currentEventID() -> UInt64? {
            FSEventsGetCurrentEventId()
        }

        func observe(
            rootPath: String,
            libraryID: UUID,
            normalizedExclusions: [String],
            sinceEventID: UInt64?,
            onChange: @escaping @Sendable (LibraryInvalidation) -> Void
        ) -> (any LibraryObservation)? {
            FSEventsWatcher(
                rootPath: rootPath,
                libraryID: libraryID,
                sinceEventID: sinceEventID ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency: latency
            ) { events in
                onChange(FSEventsEventClassifier.classify(
                    events: events,
                    canonicalRootPath: rootPath,
                    normalizedExclusions: normalizedExclusions
                ))
            }
        }
    }

    extension LibraryChangeMonitor {
        func ingestRawFSEventsForTesting(_ events: [RawFileSystemEvent], libraryID: UUID) {
            ingestForTesting(libraryID: libraryID) { root, exclusions in
                FSEventsEventClassifier.classify(
                    events: events,
                    canonicalRootPath: root,
                    normalizedExclusions: exclusions
                )
            }
        }
    }

    enum FSEventsEventClassifier {
        static func realPath(of path: String) -> String {
            guard let resolved = Darwin.realpath(path, nil) else {
                return stripTrailingSlash(path)
            }
            defer { free(resolved) }
            return stripTrailingSlash(String(cString: resolved))
        }

        static func classify(
            events: [RawFileSystemEvent],
            canonicalRootPath: String,
            normalizedExclusions: [String]
        ) -> LibraryInvalidation {
            let cleanRoot = normalizeComparisonPath(canonicalRootPath)
            let rootPrefix = cleanRoot == "/" ? "/" : cleanRoot + "/"

            var dirtyPaths: Set<String> = []
            var needsFullRescan = false
            var rootChanged = false

            let fullScanMask = UInt32(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped
                    | kFSEventStreamEventFlagEventIdsWrapped
                    | kFSEventStreamEventFlagMount
                    | kFSEventStreamEventFlagUnmount
            )

            for event in events {
                let flags = event.flags

                // History replay sentinel with no item/root/rescan flags carries no filesystem change.
                if flags == UInt32(kFSEventStreamEventFlagHistoryDone) {
                    continue
                }

                if (flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0 {
                    rootChanged = true
                    needsFullRescan = true
                    continue
                }

                if (flags & fullScanMask) != 0 {
                    needsFullRescan = true
                    continue
                }

                let eventPath = normalizeComparisonPath(event.path)
                if eventPath == cleanRoot {
                    needsFullRescan = true
                    continue
                }

                guard let suffix = LibraryFileSystem.pathSuffix(eventPath, afterFolderPrefix: rootPrefix) else {
                    // Ancestor path change (e.g. a parent folder containing the library root moved/changed).
                    let ancestorPrefix = eventPath == "/" ? "/" : eventPath + "/"
                    if LibraryFileSystem.pathSuffix(cleanRoot, afterFolderPrefix: ancestorPrefix) != nil {
                        rootChanged = true
                        needsFullRescan = true
                    }
                    continue
                }

                var relativePath = String(suffix)
                guard !relativePath.isEmpty else {
                    needsFullRescan = true
                    continue
                }

                let isDirectory = (flags & UInt32(kFSEventStreamEventFlagItemIsDir)) != 0
                let isFile = (flags & UInt32(kFSEventStreamEventFlagItemIsFile)) != 0

                if !isDirectory, relativePath.hasSuffix(".icloud") {
                    let scalars = relativePath.unicodeScalars
                    let start = scalars.lastIndex(of: "/").map { scalars.index(after: $0) } ?? scalars.startIndex
                    if let logical = ICloudDrive.logicalName(forPlaceholder: String(scalars[start...])) {
                        relativePath = String(scalars[..<start]) + logical
                    }
                }

                if LibraryFileSystem.isPathExcluded(
                    relativePath: relativePath,
                    normalizedExclusions: normalizedExclusions,
                    isDirectory: isDirectory
                ) {
                    continue
                }

                // Links can have aliases outside the reported path. Directory events
                // can affect arbitrary descendants.
                let linkFlags = UInt32(kFSEventStreamEventFlagItemIsSymlink | kFSEventStreamEventFlagItemIsHardlink |
                    kFSEventStreamEventFlagItemIsLastHardlink)
                if isDirectory || flags & linkFlags != 0 {
                    needsFullRescan = true
                    continue
                }

                if isFile {
                    let ext = (relativePath as NSString).pathExtension
                    if DocumentFormat.from(fileExtension: ext) != nil {
                        dirtyPaths.insert(relativePath)
                    }
                    continue
                }

                // Coalesced or flag-ambiguous event inside a non-excluded path: trigger a full scan.
                needsFullRescan = true
            }

            if needsFullRescan {
                return .fullRescan(rootChanged: rootChanged)
            }
            if !dirtyPaths.isEmpty {
                return .rescanPaths(dirtyPaths)
            }
            return .ignore
        }

        private static func normalizeComparisonPath(_ path: String) -> String {
            let stripped = stripTrailingSlash(path)
            // Foundation's `URL.resolvingSymlinksInPath()` strips `/private` from `/private/var`,
            // `/private/tmp`, and `/private/etc`, whereas macOS FSEvents and `realpath()` include `/private`.
            if stripped == "/var" || stripped.utf8.starts(with: "/var/".utf8)
                || stripped == "/tmp" || stripped.utf8.starts(with: "/tmp/".utf8)
                || stripped == "/etc" || stripped.utf8.starts(with: "/etc/".utf8) {
                return "/private" + stripped
            }
            return stripped
        }

        private static func stripTrailingSlash(_ path: String) -> String {
            guard path.count > 1, path.hasSuffix("/") else { return path }
            return String(path.dropLast())
        }
    }

    private final class FSEventsCallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable ([RawFileSystemEvent]) -> Void)?
        private var stopped = false

        init(handler: @escaping @Sendable ([RawFileSystemEvent]) -> Void) {
            self.handler = handler
        }

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func deliver(_ events: [RawFileSystemEvent]) {
            lock.lock()
            let activeHandler = stopped ? nil : handler
            lock.unlock()
            activeHandler?(events)
        }

        func invalidate() {
            lock.lock()
            stopped = true
            handler = nil
            lock.unlock()
        }
    }

    private let neonInkFSEventsCallback: FSEventStreamCallback = { (
        _: ConstFSEventStreamRef,
        clientCallBackInfo: UnsafeMutableRawPointer?,
        numEvents: Int,
        eventPaths: UnsafeMutableRawPointer,
        eventFlags: UnsafePointer<FSEventStreamEventFlags>,
        eventIds: UnsafePointer<FSEventStreamEventId>
    ) in
        guard let clientCallBackInfo, numEvents > 0 else { return }
        let box = Unmanaged<FSEventsCallbackBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
        guard !box.isStopped else { return }

        let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
        guard let paths = (cfArray as NSArray) as? [String], !paths.isEmpty else { return }

        let count = min(numEvents, paths.count)
        var batch: [RawFileSystemEvent] = []
        batch.reserveCapacity(count)
        for index in 0..<count {
            batch.append(
                RawFileSystemEvent(
                    path: paths[index],
                    flags: eventFlags[index],
                    eventID: eventIds[index]
                )
            )
        }
        box.deliver(batch)
    }

    /// Safe, leak-free recursive macOS FSEvents watcher running strictly on a background serial DispatchQueue.
    package final class FSEventsWatcher: LibraryObservation, @unchecked Sendable {
        private let lock = NSLock()
        private var stream: FSEventStreamRef?
        private let callbackBox: FSEventsCallbackBox
        private let queue: DispatchQueue

        package init?(
            rootPath: String,
            libraryID: UUID,
            sinceEventID: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency: TimeInterval = 0.05,
            onEvents: @escaping @Sendable ([RawFileSystemEvent]) -> Void
        ) {
            let box = FSEventsCallbackBox(handler: onEvents)
            let queue = DispatchQueue(
                label: "com.neonink.changes.fsevents.\(libraryID.uuidString)",
                qos: .utility
            )

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { pointer in
                    guard let pointer else { return nil }
                    _ = Unmanaged<FSEventsCallbackBox>.fromOpaque(pointer).retain()
                    return pointer
                },
                release: { pointer in
                    guard let pointer else { return }
                    Unmanaged<FSEventsCallbackBox>.fromOpaque(pointer).release()
                },
                copyDescription: nil
            )

            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
            )
            let realRootPath = FSEventsEventClassifier.realPath(of: rootPath)
            let pathsToWatch = [realRootPath] as CFArray

            guard let createdStream = FSEventStreamCreate(
                kCFAllocatorDefault,
                neonInkFSEventsCallback,
                &context,
                pathsToWatch,
                sinceEventID,
                max(0.01, latency),
                flags
            ) else {
                return nil
            }

            self.callbackBox = box
            self.queue = queue
            self.stream = createdStream

            FSEventStreamSetDispatchQueue(createdStream, queue)
            if !FSEventStreamStart(createdStream) {
                FSEventStreamInvalidate(createdStream)
                FSEventStreamRelease(createdStream)
                self.stream = nil
                box.invalidate()
                return nil
            }
        }

        package func stop() {
            callbackBox.invalidate()
            lock.lock()
            let activeStream = stream
            stream = nil
            lock.unlock()

            if let activeStream {
                FSEventStreamStop(activeStream)
                FSEventStreamInvalidate(activeStream)
                FSEventStreamRelease(activeStream)
            }
        }

        deinit {
            stop()
        }
    }
#endif
