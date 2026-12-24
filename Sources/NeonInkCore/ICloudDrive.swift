import Darwin
import Foundation

package enum ICloudAvailability: Hashable, Sendable {
    case local, cloudOnly, downloading, missing, inaccessible, unavailable
}

package struct ICloudMetadata: Hashable, Sendable {
    package let isUbiquitous: Bool
    package let availability: ICloudAvailability

    package init(isUbiquitous: Bool, availability: ICloudAvailability) {
        self.isUbiquitous = isUbiquitous
        self.availability = availability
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
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey
            ])
            let ubiquitous = values.isUbiquitousItem == true
            let remote = values.ubiquitousItemDownloadingStatus == .notDownloaded
            if remote && !ubiquitous { return ICloudMetadata(isUbiquitous: false, availability: .unavailable) }
            return ICloudMetadata(isUbiquitous: ubiquitous, availability: remote
                ? (values.ubiquitousItemIsDownloading == true ? .downloading : .cloudOnly) : .local)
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
        if result.isLocal, info.st_flags & UInt32(SF_DATALESS) != 0 {
            return ICloudMetadata(isUbiquitous: result.isUbiquitous, availability: .unavailable)
        }
        return result
    }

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

        try await authorize()
        let initial = try snapshot(library, relativePath)
        if initial.metadata.isLocal { return }
        try initial.metadata.requireDownload()
        try await authorize()
        let checked = try snapshot(library, relativePath)
        guard checked.item == initial.item else { throw ICloudDownloadError.inaccessible }
        if checked.metadata.isLocal { return }
        try checked.metadata.requireDownload()
        try Task.checkCancellation()
        if checked.metadata.availability == .cloudOnly {
            do {
                try startDownload(checked.item.logicalURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ICloudDownloadError.failed
            }
        }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            try await authorize()
            let next = try snapshot(library, relativePath)
            // A legacy stub disappears when the provider installs the logical file.
            let installed = initial.item.placeholder && !next.item.placeholder
                && initial.item.parent == next.item.parent && next.metadata.isUbiquitous
            guard next.item == initial.item || installed else { throw ICloudDownloadError.inaccessible }
            if next.metadata.isLocal { return }
            try next.metadata.requireDownload()
            guard ContinuousClock.now < deadline else { throw ICloudDownloadError.timedOut }
            try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(350))), clock: .continuous)
        }
    }

    private func snapshot(_ library: LibraryRecord, _ path: String) throws -> (item: ICloudItem, metadata: ICloudMetadata) {
        try Self.withoutMaterializing {
            let item = try ICloudItem(library: library, path: path)
            var metadata = inspectExisting(item.physicalURL)
            if item.placeholder {
                guard metadata.isUbiquitous else { throw ICloudDownloadError.missing }
                if metadata.isLocal { metadata = ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) }
            }
            // Foundation metadata calls can block. Repeat the pinned walk before trusting their result.
            guard try ICloudItem(library: library, path: path) == item else { throw ICloudDownloadError.inaccessible }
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
