import Foundation
import os

/// Short-lived evidence across the gap between an atomic save and the watcher
/// catching up. No paths, contents or reader state go into the writer.
struct DocumentReplacement: Sendable {
    let libraryID: UUID
    let previous: FilesystemIdentity
    let current: FilesystemIdentity

    private static let recent = OSAllocatedUnfairLock<[Self]>(initialState: [])

    func record() {
        Self.recent.withLock {
            if $0.count == 512 { $0.removeFirst() }
            $0.append(self)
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
