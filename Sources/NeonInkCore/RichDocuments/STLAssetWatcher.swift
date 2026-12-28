import Darwin
import Foundation

/// Event-driven, off-main STL observer backed by `STLMeshLoader`'s descriptor,
/// symlink, root-identity, exclusion and package guards without polling.
///
/// Delivery contract:
/// - Fires `onChange` once per distinct settled change and immediately advances its
///   internal baseline so unrelated sibling saves in the same folder do not re-trigger
///   callbacks before the caller re-arms.
/// - On deletion, rename-away, or validation failure (such as a symlink swap), latches
///   an unavailable state once and retains immediate-parent coverage so a later valid
///   recreate or repair notifies for recovery without polling.
/// - Callers should re-arm against the newly loaded mesh after a successful reload and
///   may keep the existing watcher alive across transient reload failures to recover on
///   a future valid write or recreate.
///
/// Limitations:
/// - Uses local Darwin kqueue vnode events on the file and its immediate parent directory;
///   remote writes made from another host on SMB/NFS shares do not deliver local vnode
///   events and are not detected without polling.
/// - Ancestor directories above the immediate parent are not watched.
public actor STLAssetWatcher {
    public enum Target: Sendable {
        case standalone(canonicalURL: URL)
        case library(library: LibraryRecord, relativePath: String)
    }

    public enum ArmOutcome: Equatable, Sendable {
        /// Target matches `loaded` and vnode sources are armed on the file and parent.
        case watching
        /// Target changed, disappeared, or failed security/containment validation;
        /// caller should reload rather than display `loaded`.
        case needsReload
        /// Watch could not be armed (e.g., watch-setup failure while `loaded` remains
        /// valid and unchanged, cancelled task, or unverifiable revision); caller may
        /// keep `loaded` without looping reloads.
        case unarmed
    }

    private struct WatchHandles {
        let parentFD, fileFD: Int32
        let parentIdentity, fileIdentity: STLFileIdentity

        func close() {
            _ = Darwin.close(parentFD)
            _ = Darwin.close(fileFD)
        }
    }

    private enum WatchHandleSetup {
        case handles(WatchHandles), setupFailed, invalidTarget
    }

    private enum FileEventFDOpen {
        case opened(fd: Int32, identity: STLFileIdentity), targetMoved, setupFailed
    }

    private enum ReconcileOutcome {
        case unchanged(STLFileStamp), changed, unarmed
    }

    private enum Baseline: Equatable {
        case present(STLFileStamp), unavailable
    }

    private struct Inspection: Equatable {
        let stamp: STLFileStamp
        let parentIdentity: STLFileIdentity
    }

    private enum SettleState {
        case idle
        case checking(Inspection?, remaining: Int)
    }

    public struct Timings: Equatable, Sendable {
        public var parentQuietPeriod: Duration
        public var fileWriteQuietPeriod: Duration
        public var settleDelay: Duration

        public static let `default` = Timings()

        public init(
            parentQuietPeriod: Duration = .milliseconds(80),
            fileWriteQuietPeriod: Duration = .milliseconds(200),
            settleDelay: Duration = .milliseconds(60)
        ) {
            self.parentQuietPeriod = parentQuietPeriod
            self.fileWriteQuietPeriod = fileWriteQuietPeriod
            self.settleDelay = settleDelay
        }
    }

    private static let maxSettleChecks = 3

    private let timings: Timings
    private let queue = DispatchQueue(label: "com.neonink.stl-asset-watcher", qos: .utility)
    private var generation: UInt64 = 0
    private var parentSource: (any DispatchSourceFileSystemObject)?
    private var fileSource: (any DispatchSourceFileSystemObject)?
    private var debounceTask: Task<Void, Never>?
    private var target: Target?
    private var baseline: Baseline?
    private var watchedParentIdentity: STLFileIdentity?
    private var watchedFileIdentity: STLFileIdentity?
    private var pendingFileWrite = false
    private var settleState: SettleState = .idle
    private var onChange: (@Sendable () -> Void)?

    public init(timings: Timings = .default) {
        self.timings = timings
    }

    isolated deinit { stop() }

    public func stop() {
        generation &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        parentSource?.cancel()
        parentSource = nil
        fileSource?.cancel()
        fileSource = nil
        target = nil
        baseline = nil
        watchedParentIdentity = nil
        watchedFileIdentity = nil
        pendingFileWrite = false
        settleState = .idle
        onChange = nil
    }

    public func arm(target: Target, loaded: LoadedSTLMesh, onChange: @escaping @Sendable () -> Void) -> ArmOutcome {
        stop()
        guard !Task.isCancelled else { return .unarmed }

        let hasValidRevision = DocumentRevisionHasher.isValidRevision(loaded.contentRevision)
        guard loaded.fileStamp != nil || hasValidRevision else { return .unarmed }

        let handles: WatchHandles
        switch Self.openWatchHandles(for: target) {
        case .invalidTarget:
            return .needsReload
        case .setupFailed:
            guard !Task.isCancelled else { return .unarmed }
            let outcome = Self.reconcile(target: target, loaded: loaded, watched: nil, hasValidRevision: hasValidRevision)
            if case .changed = outcome { return .needsReload }
            return .unarmed
        case .handles(let openedHandles):
            handles = openedHandles
        }

        guard !Task.isCancelled else {
            handles.close()
            return .unarmed
        }

        let gen = generation
        self.target = target
        self.onChange = onChange
        installParentSource(fd: handles.parentFD, identity: handles.parentIdentity, generation: gen)
        installFileSource(fd: handles.fileFD, identity: handles.fileIdentity, generation: gen)

        let outcome = Self.reconcile(
            target: target,
            loaded: loaded,
            watched: handles,
            hasValidRevision: hasValidRevision
        )
        guard !Task.isCancelled else {
            stop()
            return .unarmed
        }
        guard case .unchanged(let stamp) = outcome else {
            stop()
            if case .changed = outcome { return .needsReload }
            return .unarmed
        }
        baseline = .present(stamp)
        return .watching
    }

    private func installParentSource(fd: Int32, identity: STLFileIdentity, generation: UInt64) {
        parentSource?.cancel()
        watchedParentIdentity = identity
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            Task { await self?.noteEvent(gen: generation, isFileWrite: false) }
        }
        source.setCancelHandler { _ = Darwin.close(fd) }
        parentSource = source
        source.resume()
    }

    private func installFileSource(fd: Int32, identity: STLFileIdentity, generation: UInt64) {
        fileSource?.cancel()
        watchedFileIdentity = identity
        // Include `.attrib` so standalone `ftruncate`/`O_TRUNC` wakes evaluation;
        // only `.write`/`.extend` marks `isFileWrite` so metadata-only touches do not
        // trigger false reloads when write-generation counts are unavailable.
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            let isWrite = !flags.intersection([.write, .extend]).isEmpty
            Task { await self?.noteEvent(gen: generation, isFileWrite: isWrite) }
        }
        source.setCancelHandler { _ = Darwin.close(fd) }
        fileSource = source
        source.resume()
    }

    private func detachFileSource() {
        fileSource?.cancel()
        fileSource = nil
        watchedFileIdentity = nil
    }

    private func noteEvent(gen: UInt64, isFileWrite: Bool) {
        guard gen == generation else { return }
        // Directory churn must not postpone an already scheduled inspection or
        // reset stamp settlement. Only another write needs a fresh quiet period.
        if !isFileWrite, debounceTask != nil { return }
        if isFileWrite { pendingFileWrite = true }
        settleState = .idle
        let delay = pendingFileWrite ? timings.fileWriteQuietPeriod : timings.parentQuietPeriod
        scheduleEvaluation(gen: gen, delay: delay)
    }

    private func scheduleEvaluation(gen: UInt64, delay: Duration) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.evaluateChange(gen: gen)
        }
    }

    private func evaluateChange(gen: UInt64) {
        guard !Task.isCancelled, gen == generation,
              let target, let baseline, let watchedParentIdentity, let onChange else {
            return
        }
        debounceTask = nil

        let inspection = Self.inspect(target: target)
        guard !Task.isCancelled else { return }

        guard hasChanged(
            inspection: inspection,
            baseline: baseline,
            watchedParentIdentity: watchedParentIdentity,
            hadFileWrite: pendingFileWrite
        ) else {
            pendingFileWrite = false
            settleState = .idle
            if inspection == nil, refreshMissingFileParent(target, gen: gen) {
                noteEvent(gen: gen, isFileWrite: true)
            }
            return
        }

        switch settleState {
        case .idle:
            settleState = .checking(inspection, remaining: Self.maxSettleChecks - 1)
            scheduleEvaluation(gen: gen, delay: timings.settleDelay)
            return
        case .checking(let previous, let remaining):
            if previous != inspection, remaining > 0 {
                settleState = .checking(inspection, remaining: remaining - 1)
                scheduleEvaluation(gen: gen, delay: timings.settleDelay)
                return
            }
        }

        pendingFileWrite = false
        settleState = .idle

        let needsFollowUp = commitBaselineAndRefreshSources(
            target: target,
            inspection: inspection,
            watchedParentIdentity: watchedParentIdentity,
            gen: gen
        )
        onChange()
        if needsFollowUp {
            noteEvent(gen: gen, isFileWrite: true)
        }
    }

    private func hasChanged(
        inspection: Inspection?,
        baseline: Baseline,
        watchedParentIdentity: STLFileIdentity,
        hadFileWrite: Bool
    ) -> Bool {
        guard let inspection else {
            if case .present = baseline { return true }
            return false
        }
        if inspection.parentIdentity != watchedParentIdentity { return true }
        switch baseline {
        case .unavailable:
            return true
        case .present(let previousStamp):
            if let unchanged = inspection.stamp.compareData(with: previousStamp) {
                return !unchanged
            }
            // Write-generation count unavailable (non-APFS or writable mmap) on same inode and size.
            if fileSource == nil || watchedFileIdentity != inspection.stamp.identity {
                return true
            }
            return hadFileWrite
        }
    }

    private func commitBaselineAndRefreshSources(
        target: Target,
        inspection: Inspection?,
        watchedParentIdentity: STLFileIdentity,
        gen: UInt64
    ) -> Bool {
        guard let inspection else {
            detachFileSource()
            baseline = .unavailable
            return refreshMissingFileParent(target, gen: gen)
        }

        if inspection.parentIdentity != watchedParentIdentity {
            if case .handles(let handles) = Self.openWatchHandles(for: target) {
                installParentSource(fd: handles.parentFD, identity: handles.parentIdentity, generation: gen)
                installFileSource(fd: handles.fileFD, identity: handles.fileIdentity, generation: gen)
                baseline = .present(inspection.stamp)
                let afterStamp = STLFileStamp.capture(fd: handles.fileFD)
                return handles.fileIdentity != inspection.stamp.identity || afterStamp != inspection.stamp
            }
            detachFileSource()
            baseline = .unavailable
            return refreshMissingFileParent(target, gen: gen)
        }

        if fileSource == nil || watchedFileIdentity != inspection.stamp.identity {
            switch Self.openFileWatchFD(
                for: target,
                expectedParentIdentity: watchedParentIdentity,
                expectedFileIdentity: inspection.stamp.identity
            ) {
            case .opened(let fileFD, let identity):
                installFileSource(fd: fileFD, identity: identity, generation: gen)
                baseline = .present(inspection.stamp)
                return STLFileStamp.capture(fd: fileFD) != inspection.stamp
            case .targetMoved:
                detachFileSource()
                baseline = .present(inspection.stamp)
                return true
            case .setupFailed:
                detachFileSource()
                baseline = .present(inspection.stamp)
                return false
            }
        }

        baseline = .present(inspection.stamp)
        return false
    }

    private static func inspect(target: Target) -> Inspection? {
        STLMeshLoader.withValidatedTarget(target) { opened in
            guard let stamp = STLFileStamp.capture(fd: opened.fileFD),
                  let parentIdentity = currentParentIdentity(for: opened),
                  (try? opened.revalidate()) != nil else {
                return nil
            }
            return Inspection(stamp: stamp, parentIdentity: parentIdentity)
        }
    }

    private static func openVerifiedDirectoryFD(
        at path: String,
        under directoryFD: Int32,
        expectedRealPath: String,
        isCaseSensitive: Bool? = nil
    ) -> (fd: Int32, identity: STLFileIdentity)? {
        var flags: Int32 = O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        if directoryFD != AT_FDCWD { flags |= O_RESOLVE_BENEATH }
        let fd = Darwin.openat(directoryFD, path, flags)
        guard fd >= 0 else { return nil }
        // With no standalone file yet, query the replacement directory itself.
        // Keep exact matching if its volume cannot report case sensitivity.
        let sensitive = isCaseSensitive ?? (Darwin.fpathconf(fd, _PC_CASE_SENSITIVE) != 0)
        guard let identity = STLFileIdentity.captureDirectory(fd: fd),
              let realPath = DocumentPathUtilities.realPathForFD(fd),
              DocumentWritePathGuard.pathsMatch(realPath, expectedRealPath, isCaseSensitive: sensitive) else {
            _ = Darwin.close(fd)
            return nil
        }
        return (fd, identity)
    }

    /// A replacement directory may exist before the exporter recreates the file.
    /// Recheck after installing the source to cover a create during the handoff.
    private func refreshMissingFileParent(_ target: Target, gen: UInt64) -> Bool {
        let parent: (fd: Int32, identity: STLFileIdentity)?
        switch target {
        case .standalone(let url):
            guard let path = PinnedFileAccess.authorizedCanonicalRootComponents(for: url.path)?.canonicalPath else { return false }
            let directory = (path as NSString).deletingLastPathComponent
            parent = Self.openVerifiedDirectoryFD(at: directory, under: AT_FDCWD, expectedRealPath: directory)
        case .library(let library, let path):
            guard let (root, sensitive) = try? STLMeshLoader.openValidatedRoot(relativePath: path, in: library) else { return false }
            defer { root.close() }
            guard !DocumentPathUtilities.hasPackageAncestorOnDisk(realRelativePath: path, pinnedRootRealPath: root.realPath, includeLeaf: false) else { return false }
            parent = Self.openParentEventFD(filePath: (root.realPath as NSString).appendingPathComponent(path),
                                            root: root, relativePath: path, isCaseSensitive: sensitive)
        }
        guard let parent else { return false }
        guard parent.identity != watchedParentIdentity else {
            _ = Darwin.close(parent.fd)
            return false
        }
        installParentSource(fd: parent.fd, identity: parent.identity, generation: gen)
        return Self.inspect(target: target) != nil
    }

    private static func openParentEventFD(for opened: STLMeshLoader.OpenedTarget) -> (fd: Int32, identity: STLFileIdentity)? {
        openParentEventFD(filePath: opened.fileRealPath, root: opened.pinnedRoot,
                          relativePath: opened.canonicalRelativePath, isCaseSensitive: opened.isCaseSensitive)
    }

    private static func openParentEventFD(
        filePath: String, root: PinnedFileAccess.PinnedRoot?, relativePath: String?, isCaseSensitive: Bool
    ) -> (fd: Int32, identity: STLFileIdentity)? {
        if let root, let rel = relativePath {
            let dir = (rel as NSString).deletingLastPathComponent
            if dir.isEmpty || dir == "." {
                guard let parent = openVerifiedDirectoryFD(
                    at: root.realPath,
                    under: AT_FDCWD,
                    expectedRealPath: root.realPath,
                    isCaseSensitive: isCaseSensitive
                ) else { return nil }
                guard parent.identity == STLFileIdentity.captureDirectory(fd: root.fd) else {
                    _ = Darwin.close(parent.fd)
                    return nil
                }
                return parent
            }
            let expectedParentPath = (filePath as NSString).deletingLastPathComponent
            return openVerifiedDirectoryFD(
                at: dir,
                under: root.fd,
                expectedRealPath: expectedParentPath,
                isCaseSensitive: isCaseSensitive
            )
        }
        let expectedParentPath = (filePath as NSString).deletingLastPathComponent
        return openVerifiedDirectoryFD(
            at: expectedParentPath,
            under: AT_FDCWD,
            expectedRealPath: expectedParentPath,
            isCaseSensitive: isCaseSensitive
        )
    }

    private static func openFileEventFD(for opened: STLMeshLoader.OpenedTarget) -> FileEventFDOpen {
        let fileFD: Int32
        if let root = opened.pinnedRoot, let rel = opened.canonicalRelativePath {
            fileFD = Darwin.openat(root.fd, rel, O_EVTONLY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_NONBLOCK | O_CLOEXEC)
        } else {
            fileFD = Darwin.open(opened.fileRealPath, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fileFD >= 0 else {
            switch errno {
            case ENOENT, ELOOP, EXDEV, EISDIR, ENOTDIR: return .targetMoved
            default: return .setupFailed
            }
        }
        guard let openedIdentity = STLFileIdentity.captureRegularFile(fd: opened.fileFD),
              let watchedIdentity = STLFileIdentity.captureRegularFile(fd: fileFD),
              watchedIdentity == openedIdentity else {
            _ = Darwin.close(fileFD)
            return .targetMoved
        }
        return .opened(fd: fileFD, identity: watchedIdentity)
    }

    private static func openWatchHandles(for target: Target) -> WatchHandleSetup {
        let result = STLMeshLoader.withValidatedTarget(target) { opened -> WatchHandleSetup? in
            guard let parent = openParentEventFD(for: opened) else { return .setupFailed }
            var parentFD = parent.fd
            defer { if parentFD >= 0 { _ = Darwin.close(parentFD) } }

            guard case .opened(let rawFileFD, let fileIdentity) = openFileEventFD(for: opened) else {
                return .setupFailed
            }
            var fileFD = rawFileFD
            defer { if fileFD >= 0 { _ = Darwin.close(fileFD) } }

            guard currentParentIdentity(for: opened) == parent.identity,
                  (try? opened.revalidate()) != nil else {
                return .setupFailed
            }

            let handles = WatchHandles(
                parentFD: parentFD,
                fileFD: fileFD,
                parentIdentity: parent.identity,
                fileIdentity: fileIdentity
            )
            parentFD = -1
            fileFD = -1
            return .handles(handles)
        }
        return result ?? .invalidTarget
    }

    private static func openFileWatchFD(
        for target: Target,
        expectedParentIdentity: STLFileIdentity,
        expectedFileIdentity: STLFileIdentity
    ) -> FileEventFDOpen {
        let result = STLMeshLoader.withValidatedTarget(target) { opened -> FileEventFDOpen? in
            guard STLFileIdentity.captureRegularFile(fd: opened.fileFD) == expectedFileIdentity,
                  currentParentIdentity(for: opened) == expectedParentIdentity else {
                return .targetMoved
            }
            switch openFileEventFD(for: opened) {
            case .targetMoved: return .targetMoved
            case .setupFailed: return .setupFailed
            case .opened(let fileFD, let identity):
                guard identity == expectedFileIdentity,
                      currentParentIdentity(for: opened) == expectedParentIdentity,
                      (try? opened.revalidate()) != nil else {
                    _ = Darwin.close(fileFD)
                    return .targetMoved
                }
                return .opened(fd: fileFD, identity: identity)
            }
        }
        return result ?? .targetMoved
    }

    private static func reconcile(
        target: Target,
        loaded: LoadedSTLMesh,
        watched: WatchHandles?,
        hasValidRevision: Bool
    ) -> ReconcileOutcome {
        let result = STLMeshLoader.withValidatedTarget(target) { opened -> ReconcileOutcome? in
            guard let before = STLFileStamp.capture(fd: opened.fileFD) else { return nil }
            if let watched,
               before.identity != watched.fileIdentity || currentParentIdentity(for: opened) != watched.parentIdentity {
                return .changed
            }

            if let loadedStamp = loaded.fileStamp, let unchanged = loadedStamp.compareData(with: before) {
                guard unchanged, before.size == loaded.fileSizeBytes else { return .changed }
            } else {
                guard hasValidRevision else { return .unarmed }
                guard before.size == loaded.fileSizeBytes else { return .changed }
                guard before.size <= Int64(STLMeshLimits.defaultMaxFileBytes) else { return .unarmed }
                guard let digest = try? DocumentRevisionHasher.sha256Hex(fileDescriptor: opened.fileFD, maxBytes: Int(before.size)),
                      digest == loaded.contentRevision,
                      STLFileStamp.capture(fd: opened.fileFD) == before else {
                    return .changed
                }
            }

            if let watched, currentParentIdentity(for: opened) != watched.parentIdentity {
                return .changed
            }
            guard (try? opened.revalidate()) != nil else { return .changed }
            return .unchanged(before)
        }
        return result ?? .changed
    }

    private static func currentParentIdentity(for opened: STLMeshLoader.OpenedTarget) -> STLFileIdentity? {
        if let root = opened.pinnedRoot, let rel = opened.canonicalRelativePath {
            let dir = (rel as NSString).deletingLastPathComponent
            if dir.isEmpty || dir == "." {
                return STLFileIdentity.captureDirectory(fd: root.fd)
            }
        }
        guard let parent = openParentEventFD(for: opened) else { return nil }
        _ = Darwin.close(parent.fd)
        return parent.identity
    }
}
