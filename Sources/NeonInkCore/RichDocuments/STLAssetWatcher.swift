import Darwin
import Foundation

/// Event-driven, off-main STL observer backed by `STLMeshLoader`'s descriptor,
/// symlink, root-identity, exclusion and package guards without polling.
public actor STLAssetWatcher {
    public enum Target: Sendable {
        case standalone(canonicalURL: URL)
        case library(library: LibraryRecord, relativePath: String)
    }

    public enum ArmOutcome: Equatable, Sendable {
        case watching, needsReload, unarmed
    }

    private struct WatchHandles {
        let parentFD: Int32
        let fileFD: Int32
        let parentIdentity: STLFileIdentity
        let fileIdentity: STLFileIdentity

        func close() {
            _ = Darwin.close(parentFD)
            _ = Darwin.close(fileFD)
        }
    }

    private enum ReconcileOutcome {
        case unchanged(STLFileStamp), changed, unarmed
    }

    private let queue = DispatchQueue(label: "com.neonink.stl-asset-watcher", qos: .utility)
    private var generation: UInt64 = 0
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var debounceTask: Task<Void, Never>?
    private var target: Target?
    private var baseline: STLFileStamp?
    private var watchedParentIdentity: STLFileIdentity?
    private var pendingFileEvent = false
    private var onChange: (@Sendable () -> Void)?

    public init() {}

    isolated deinit { stop() }

    public func stop() {
        generation &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        target = nil
        baseline = nil
        watchedParentIdentity = nil
        pendingFileEvent = false
        onChange = nil
    }

    public func arm(target: Target, loaded: LoadedSTLMesh, onChange: @escaping @Sendable () -> Void) -> ArmOutcome {
        stop()
        guard !Task.isCancelled else { return .unarmed }

        let hasValidRevision = DocumentRevisionHasher.isValidRevision(loaded.contentRevision)
        guard loaded.fileStamp != nil || hasValidRevision else { return .unarmed }

        guard let handles = Self.openWatchHandles(for: target) else {
            return .needsReload
        }
        guard !Task.isCancelled else {
            handles.close()
            return .unarmed
        }

        let gen = generation
        self.target = target
        self.onChange = onChange
        installSources(parentFD: handles.parentFD, fileFD: handles.fileFD, generation: gen)

        let outcome = Self.reconcile(
            target: target,
            loaded: loaded,
            watched: handles,
            hasValidRevision: hasValidRevision
        )
        guard !Task.isCancelled, generation == gen else {
            if generation == gen { stop() }
            return .unarmed
        }
        guard case .unchanged(let stamp) = outcome else {
            stop()
            if case .changed = outcome { return .needsReload }
            return .unarmed
        }
        baseline = stamp
        watchedParentIdentity = handles.parentIdentity
        return .watching
    }

    private func installSources(parentFD: Int32, fileFD: Int32, generation: UInt64) {
        let specs: [(Int32, DispatchSource.FileSystemEvent, Bool)] = [
            (parentFD, [.write, .delete, .rename, .revoke], false),
            (fileFD, [.write, .extend, .delete, .rename, .revoke], true)
        ]
        sources = specs.map { fd, mask, isFile in
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
            source.setEventHandler { [weak self] in
                Task { await self?.noteEvent(gen: generation, isFile: isFile) }
            }
            source.setCancelHandler { _ = Darwin.close(fd) }
            source.resume()
            return source
        }
    }

    private func noteEvent(gen: UInt64, isFile: Bool) {
        guard gen == generation else { return }
        if isFile { pendingFileEvent = true }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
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
        let hadFileEvent = pendingFileEvent
        pendingFileEvent = false

        let inspection = STLMeshLoader.withValidatedTarget(target) { opened -> (stamp: STLFileStamp, parentIdentity: STLFileIdentity)? in
            guard let stamp = STLFileStamp.capture(fd: opened.fileFD),
                  let parentIdentity = Self.currentParentIdentity(for: opened),
                  (try? opened.revalidate()) != nil else {
                return nil
            }
            return (stamp, parentIdentity)
        }

        guard !Task.isCancelled, gen == generation else { return }

        guard let inspection, inspection.parentIdentity == watchedParentIdentity else {
            onChange()
            return
        }
        let unchanged = inspection.stamp.compareData(with: baseline)
            ?? (!hadFileEvent && inspection.stamp.mtimeSec == baseline.mtimeSec && inspection.stamp.mtimeNsec == baseline.mtimeNsec)
        if !unchanged {
            onChange()
        }
    }

    private static func openWatchHandles(for target: Target) -> WatchHandles? {
        STLMeshLoader.withValidatedTarget(target) { opened in
            var parentFD: Int32 = -1
            var fileFD: Int32 = -1
            defer {
                if parentFD >= 0 { _ = Darwin.close(parentFD) }
                if fileFD >= 0 { _ = Darwin.close(fileFD) }
            }

            let expectedParentPath: String
            if let root = opened.pinnedRoot, let rel = opened.canonicalRelativePath {
                let dir = (rel as NSString).deletingLastPathComponent
                if dir.isEmpty || dir == "." {
                    expectedParentPath = root.realPath
                    parentFD = Darwin.open(root.realPath, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                    guard parentFD >= 0,
                          STLFileIdentity.captureDirectory(fd: parentFD) == STLFileIdentity.captureDirectory(fd: root.fd) else {
                        return nil
                    }
                } else {
                    expectedParentPath = (opened.fileRealPath as NSString).deletingLastPathComponent
                    parentFD = Darwin.openat(root.fd, dir, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC)
                }
                guard parentFD >= 0 else { return nil }
                fileFD = Darwin.openat(root.fd, rel, O_EVTONLY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_NONBLOCK | O_CLOEXEC)
            } else {
                expectedParentPath = (opened.fileRealPath as NSString).deletingLastPathComponent
                parentFD = Darwin.open(expectedParentPath, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard parentFD >= 0 else { return nil }
                fileFD = Darwin.open(opened.fileRealPath, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            }

            guard fileFD >= 0,
                  let parentIdentity = STLFileIdentity.captureDirectory(fd: parentFD),
                  let parentRealPath = MCPFileAccess.realPathForFD(parentFD),
                  MCPWritePathGuard.pathsMatch(parentRealPath, expectedParentPath, isCaseSensitive: opened.isCaseSensitive),
                  let openedFileIdentity = STLFileIdentity.captureRegularFile(fd: opened.fileFD),
                  let watchedFileIdentity = STLFileIdentity.captureRegularFile(fd: fileFD),
                  watchedFileIdentity == openedFileIdentity,
                  currentParentIdentity(for: opened) == parentIdentity,
                  (try? opened.revalidate()) != nil else {
                return nil
            }

            let handles = WatchHandles(
                parentFD: parentFD,
                fileFD: fileFD,
                parentIdentity: parentIdentity,
                fileIdentity: watchedFileIdentity
            )
            parentFD = -1
            fileFD = -1
            return handles
        }
    }

    private static func reconcile(
        target: Target,
        loaded: LoadedSTLMesh,
        watched: WatchHandles,
        hasValidRevision: Bool
    ) -> ReconcileOutcome {
        let result = STLMeshLoader.withValidatedTarget(target) { opened -> ReconcileOutcome? in
            guard let before = STLFileStamp.capture(fd: opened.fileFD) else { return nil }
            guard before.identity == watched.fileIdentity,
                  currentParentIdentity(for: opened) == watched.parentIdentity else {
                return .changed
            }

            if let loadedStamp = loaded.fileStamp, let unchanged = loadedStamp.compareData(with: before) {
                guard unchanged, before.size == loaded.fileSizeBytes else { return .changed }
                guard currentParentIdentity(for: opened) == watched.parentIdentity,
                      (try? opened.revalidate()) != nil else {
                    return .changed
                }
                return .unchanged(before)
            }

            guard hasValidRevision else { return .unarmed }
            guard before.size == loaded.fileSizeBytes else { return .changed }
            guard before.size <= Int64(STLMeshLimits.defaultMaxFileBytes) else { return .unarmed }

            guard let digest = try? DocumentRevisionHasher.sha256Hex(fileDescriptor: opened.fileFD, maxBytes: Int(before.size)),
                  digest == loaded.contentRevision,
                  STLFileStamp.capture(fd: opened.fileFD) == before,
                  currentParentIdentity(for: opened) == watched.parentIdentity,
                  (try? opened.revalidate()) != nil else { return .changed }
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
            let expectedParentPath = (opened.fileRealPath as NSString).deletingLastPathComponent
            return openedDirectoryIdentity(
                at: dir,
                under: root.fd,
                expectedRealPath: expectedParentPath,
                isCaseSensitive: opened.isCaseSensitive
            )
        }
        let expectedParentPath = (opened.fileRealPath as NSString).deletingLastPathComponent
        return openedDirectoryIdentity(
            at: expectedParentPath,
            under: AT_FDCWD,
            expectedRealPath: expectedParentPath,
            isCaseSensitive: opened.isCaseSensitive
        )
    }

    private static func openedDirectoryIdentity(
        at path: String,
        under directoryFD: Int32,
        expectedRealPath: String,
        isCaseSensitive: Bool
    ) -> STLFileIdentity? {
        var flags: Int32 = O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        if directoryFD != AT_FDCWD { flags |= O_RESOLVE_BENEATH }
        let fd = Darwin.openat(directoryFD, path, flags)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        guard let identity = STLFileIdentity.captureDirectory(fd: fd),
              let realPath = MCPFileAccess.realPathForFD(fd),
              MCPWritePathGuard.pathsMatch(realPath, expectedRealPath, isCaseSensitive: isCaseSensitive) else {
            return nil
        }
        return identity
    }
}
