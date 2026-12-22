import Foundation

/// Stable on-disk identity for a library root directory, pairing the POSIX `(st_dev, st_ino)`
/// identity with the persistent volume UUID when available so moved folders stay recognizable
/// across relaunches and volume remounts without storing metadata inside user libraries.
public struct LibraryRootIdentity: Codable, Equatable, Hashable, Sendable {
    public let systemNumber: UInt64
    public let fileNumber: UInt64
    public let volumeUUID: String?

    public init(
        systemNumber: UInt64,
        fileNumber: UInt64,
        volumeUUID: String? = nil
    ) {
        self.systemNumber = systemNumber
        self.fileNumber = fileNumber
        let normalized = volumeUUID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        self.volumeUUID = (normalized?.isEmpty == false) ? normalized : nil
    }

    public init(filesystemIdentity: FilesystemIdentity, volumeUUID: String? = nil) {
        self.init(
            systemNumber: filesystemIdentity.systemNumber,
            fileNumber: filesystemIdentity.fileNumber,
            volumeUUID: volumeUUID
        )
    }

    public var filesystemIdentity: FilesystemIdentity {
        FilesystemIdentity(systemNumber: systemNumber, fileNumber: fileNumber)
    }
}
