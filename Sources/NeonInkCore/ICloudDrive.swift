import Darwin
import Foundation

package enum ICloudAvailability: Hashable, Sendable {
    case local, cloudOnly, downloading, missing, inaccessible, unavailable
}

package struct ICloudMetadata: Hashable, Sendable {
    package let isUbiquitous: Bool
    package let availability: ICloudAvailability
    private(set) var downloadFailed = false
    private var needsLocalCheck = false

    package init(isUbiquitous: Bool, availability: ICloudAvailability) {
        self.isUbiquitous = isUbiquitous
        self.availability = availability
    }

    /// A stale copy remains readable even while a newer version is downloading.
    init(ubiquitous: Bool, status: URLUbiquitousItemDownloadingStatus?, downloading: Bool, directory: Bool = false, failed: Bool = false) {
        downloadFailed = failed
        isUbiquitous = ubiquitous
        if status == .downloaded || status == .current {
            availability = .local
        } else if status == .notDownloaded || downloading {
            availability = ubiquitous ? (downloading ? .downloading : .cloudOnly) : .unavailable
        } else {
            availability = ubiquitous && !directory ? .unavailable : .local
            needsLocalCheck = ubiquitous && !directory && status == nil && !failed
        }
    }

    func checkingDataless(_ dataless: Bool) -> Self {
        // An atomic save can leave a local file without a provider status briefly.
        // Only trust it after a fresh stat confirms it still has data on disk.
        if needsLocalCheck && !dataless { return Self(isUbiquitous: true, availability: .local) }
        guard dataless, isLocal || (isUbiquitous && availability == .unavailable) else { return self }
        var result = Self(isUbiquitous: isUbiquitous, availability: isUbiquitous ? .cloudOnly : .unavailable)
        result.downloadFailed = downloadFailed
        return result
    }

    package var isLocal: Bool { availability == .local }
    package var needsDownload: Bool { isUbiquitous && (availability == .cloudOnly || availability == .downloading) }
}

package enum ICloudDownloadError: Error, Equatable, Sendable {
    case missing, inaccessible, unavailable, timedOut, failed
}

package struct ICloudDrive: Sendable {
    @TaskLocal package static var current = ICloudDrive.system

    package static let system = ICloudDrive(metadata: { url in
        do {
            let values = try url.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingErrorKey
            ])
            return ICloudMetadata(
                ubiquitous: values.isUbiquitousItem == true && FileManager.default.isUbiquitousItem(at: url),
                status: values.ubiquitousItemDownloadingStatus,
                downloading: values.ubiquitousItemIsDownloading == true,
                directory: url.hasDirectoryPath,
                failed: values.ubiquitousItemDownloadingError != nil
            )
        } catch {
            return ICloudMetadata(isUbiquitous: false, availability: .inaccessible)
        }
    }, startDownload: { try FileManager.default.startDownloadingUbiquitousItem(at: $0) })

    private let inspect: @Sendable (URL) -> ICloudMetadata
    private let startDownload: @Sendable (URL) throws -> Void

    package init(
        metadata: @escaping @Sendable (URL) -> ICloudMetadata,
        startDownload: @escaping @Sendable (URL) throws -> Void = { _ in throw ICloudDownloadError.unavailable }
    ) {
        inspect = metadata
        self.startDownload = startDownload
    }

    package static func logicalName(forPlaceholder name: String) -> String? {
        guard name.unicodeScalars.first == ".", name.hasSuffix(".icloud"), name.utf8.count > 8,
              !name.utf8.contains(0), !name.utf8.contains(47) else { return nil }
        let logical = String(name.unicodeScalars.dropFirst().dropLast(7))
        return logical.unicodeScalars.first == "." ? nil : logical
    }

    package func metadata(at url: URL) -> ICloudMetadata {
        (try? Self.withoutMaterializing { inspectExisting(url) }) ?? ICloudMetadata(isUbiquitous: false, availability: .unavailable)
    }

    /// A thread policy cannot span a suspension or protect work dispatched to another thread.
    package static func withoutMaterializing<T>(_ body: () throws -> T) throws -> T {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let prior = getiopolicy_np(policy, scope)
        guard prior >= 0 else { throw ICloudDownloadError.unavailable }
        if prior == IOPOL_MATERIALIZE_DATALESS_FILES_OFF { return try body() }
        guard setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw ICloudDownloadError.unavailable
        }
        defer { _ = setiopolicy_np(policy, scope, prior) }
        return try body()
    }

    private func inspectExisting(_ url: URL) -> ICloudMetadata {
        var info = stat()
        guard url.isFileURL, !url.path.utf8.contains(0) else {
            return ICloudMetadata(isUbiquitous: false, availability: .inaccessible)
        }
        guard lstat(url.path, &info) == 0 else {
            return ICloudMetadata(isUbiquitous: false, availability: errno == ENOENT ? .missing : .inaccessible)
        }
        guard [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else {
            return ICloudMetadata(isUbiquitous: false, availability: .inaccessible)
        }
        let result = inspect(URL(fileURLWithPath: url.path, isDirectory: info.st_mode & S_IFMT == S_IFDIR))
        var fresh = stat()
        guard lstat(url.path, &fresh) == 0, info.st_dev == fresh.st_dev, info.st_ino == fresh.st_ino else {
            return ICloudMetadata(isUbiquitous: false, availability: .unavailable)
        }
        return result.checkingDataless(fresh.st_flags & UInt32(SF_DATALESS) != 0)
    }

    /// Resolve an authorized logical file, including a legacy placeholder, to its on-disk spelling.
    /// Use this spelling for stored IDs. Metadata and download also accept equivalent case
    /// on insensitive volumes. Unicode spelling follows the filesystem.
    /// This is a snapshot. Readers must still pin and validate their own file descriptor.
    package func canonicalRelativePath(in library: LibraryRecord, relativePath: String) -> String? {
        guard let result = try? snapshot(library, relativePath),
              result.metadata.isLocal || result.metadata.needsDownload else { return nil }
        return result.item.relativePath
    }

    /// Single-item lookup. For inventories already pinned by the caller,
    /// use metadata(at:) on each authorized URL to avoid reopening the root for each file.
    package func metadata(in library: LibraryRecord, relativePath: String) -> ICloudMetadata {
        do {
            return try snapshot(library, relativePath).metadata
        } catch ICloudDownloadError.missing {
            return ICloudMetadata(isUbiquitous: false, availability: .missing)
        } catch ICloudDownloadError.inaccessible {
            return ICloudMetadata(isUbiquitous: false, availability: .inaccessible)
        } catch {
            return ICloudMetadata(isUbiquitous: false, availability: .unavailable)
        }
    }

    /// Re-read scope after every suspension. Cancellation stops our wait, never a system transfer.
    package func download(
        in library: LibraryRecord,
        relativePath: String,
        isAuthorized: @Sendable () async -> Bool
    ) async throws {
        try await download(in: library, relativePath: relativePath, timeout: .seconds(60), isAuthorized: isAuthorized)
    }

    func download(
        in library: LibraryRecord,
        relativePath: String,
        timeout: Duration,
        isAuthorized: @Sendable () async -> Bool
    ) async throws {
        func authorize() async throws {
            try Task.checkCancellation()
            guard await isAuthorized() else { throw CancellationError() }
            try Task.checkCancellation()
        }

        // The deadline bounds polling. Synchronous filesystem and Foundation calls cannot be interrupted.
        let deadline = ContinuousClock.now.advanced(by: timeout)
        try await authorize()
        let initial = try snapshot(library, relativePath)
        try Task.checkCancellation()
        if initial.metadata.isLocal { return }
        try initial.metadata.requireDownload()
        try await authorize()
        let checked = try snapshot(library, relativePath)
        try Task.checkCancellation()
        guard checked.item == initial.item else {
            if checked.item.installed(from: initial.item), checked.metadata.isUbiquitous, checked.metadata.isLocal { return }
            throw ICloudDownloadError.unavailable
        }
        if checked.metadata.isLocal { return }
        try checked.metadata.requireDownload()
        if checked.metadata.availability == .cloudOnly {
            try await authorize()
            let pinned = try Self.withoutMaterializing { try ICloudItem(library: library, path: relativePath) }
            guard pinned == checked.item else { throw ICloudDownloadError.unavailable }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ICloudDownloadError.timedOut }
            do {
                try startDownload(checked.item.logicalURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ICloudDownloadError.failed
            }
        }

        var expected = checked.item
        var previousFailure = checked.metadata.downloadFailed
        while true {
            try await authorize()
            let next: (item: ICloudItem, metadata: ICloudMetadata)
            do {
                next = try snapshot(library, relativePath)
            } catch ICloudDownloadError.missing where expected.placeholder {
                // The stub may vanish during validation as its logical file arrives.
                next = try snapshot(library, relativePath)
            }
            try Task.checkCancellation()
            if next.item != expected {
                guard next.item.installed(from: expected), next.metadata.isUbiquitous else {
                    throw ICloudDownloadError.unavailable
                }
                expected = next.item
            }
            if next.metadata.isLocal { return }
            if next.metadata.downloadFailed && !previousFailure { throw ICloudDownloadError.failed }
            previousFailure = next.metadata.downloadFailed
            if next.metadata.availability != .unavailable || !next.metadata.isUbiquitous {
                try next.metadata.requireDownload()
            }
            guard ContinuousClock.now < deadline else { throw ICloudDownloadError.timedOut }
            try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(350))), clock: .continuous)
        }
    }

    /// Return the path and status of the same verified item, even during a placeholder transition.
    func snapshot(_ library: LibraryRecord, _ path: String) throws -> (item: ICloudItem, metadata: ICloudMetadata) {
        try Self.withoutMaterializing {
            let item = try ICloudItem(library: library, path: path)
            let metadata = inspectExisting(item.physicalURL)
            // Accept exactly one transition from a legacy stub to its confirmed logical item.
            let verified = try ICloudItem(library: library, path: path)
            if verified != item {
                guard verified.installed(from: item) else { throw ICloudDownloadError.unavailable }
                let installed = inspectExisting(verified.physicalURL)
                guard installed.isUbiquitous, try ICloudItem(library: library, path: path) == verified else {
                    throw ICloudDownloadError.unavailable
                }
                return (verified, installed)
            }
            if item.placeholder {
                if metadata.availability == .inaccessible { throw ICloudDownloadError.inaccessible }
                if metadata.availability == .unavailable && !metadata.isUbiquitous { throw ICloudDownloadError.unavailable }
                guard metadata.isUbiquitous else { throw ICloudDownloadError.missing }
                return (item, metadata.checkingDataless(true))
            }
            return (item, metadata)
        }
    }
}

private extension ICloudMetadata {
    func requireDownload() throws {
        if availability == .missing { throw ICloudDownloadError.missing }
        if availability == .inaccessible { throw ICloudDownloadError.inaccessible }
        guard needsDownload else { throw ICloudDownloadError.unavailable }
    }
}
