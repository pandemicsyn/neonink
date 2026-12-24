import Darwin
import Foundation
import NeonInkDocuments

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
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
            ])
            let ubiquitous = values.isUbiquitousItem == true
            let remote = values.ubiquitousItemDownloadingStatus == .notDownloaded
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
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8,
              !name.utf8.contains(0), !name.utf8.contains(47) else { return nil }
        let logical = String(name.dropFirst().dropLast(7))
        return logical.unicodeScalars.first == "." ? nil : logical
    }

    package func metadata(at url: URL) -> ICloudMetadata {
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
        ICloudMetadata(isUbiquitous: false, availability: .unavailable)
    }

    package func download(
        in library: LibraryRecord,
        relativePath: String,
        isAuthorized: @Sendable () async -> Bool
    ) async throws {
        throw ICloudDownloadError.unavailable
    }
}
