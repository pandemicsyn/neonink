import Foundation
import os

/// Short-lived evidence across the gap between an atomic save and the watcher
/// catching up. No paths, contents or reader state go into the writer.
package struct DocumentReplacement: Sendable {
    let libraryID: UUID
    let root: LibraryRootIdentity?
    let pathDigest: String
    let previous: FilesystemIdentity
    let current: FilesystemIdentity

    private static let recent = OSAllocatedUnfairLock<[Self]>(initialState: [])

    func record() {
        Self.recent.withLock {
            if $0.count == 512 { $0.removeFirst() }
            $0.append(self)
        }
    }

    /// A chosen note may follow consecutive saves, but never a write at another
    /// path followed by a move back. Compare the exact UTF-8 spelling at each hop.
    package static func confirms(
        _ id: DocumentID, root: LibraryRootIdentity, from previous: FilesystemIdentity, to current: FilesystemIdentity
    ) -> Bool {
        guard previous != current, previous.systemNumber == root.systemNumber, current.systemNumber == root.systemNumber else { return false }
        let digest = DocumentRevisionHasher.sha256Hex(data: Data(id.relativePath.utf8))
        return recent.withLock { writes in
            var result = previous
            for write in writes where write.libraryID == id.libraryID && write.previous == result {
                guard write.root == root, write.pathDigest == digest, write.current.systemNumber == root.systemNumber else { return false }
                result = write.current
            }
            return result == current
        }
    }

    static func latest(libraryID: UUID, file: FilesystemIdentity) -> FilesystemIdentity {
        recent.withLock { writes in
            var result = file
            for write in writes where write.libraryID == libraryID && write.previous == result {
                result = write.current
            }
            return result
        }
    }
}
