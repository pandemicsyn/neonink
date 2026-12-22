import Darwin
import Foundation
import os

enum DocumentWriteLockDirectory {
    static func lockDirectoryURL(stateURL: URL?) -> URL {
        let baseURL = (stateURL ?? PersistenceStore().fileURL)
            .deletingLastPathComponent()
            .standardizedFileURL
        return baseURL
            .appendingPathComponent("MCP", isDirectory: true)
            .appendingPathComponent("locks", isDirectory: true)
            .standardizedFileURL
    }

    static func ensureLockDirectory(stateURL: URL?) throws -> URL {
        let primary = lockDirectoryURL(stateURL: stateURL)
        do {
            try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
            return primary
        } catch {
            // Only fall back when no explicit stateURL was provided (e.g., restricted home directory).
            if stateURL != nil {
                let nsErr = error as NSError
                let code = nsErr.domain == NSPOSIXErrorDomain ? Int32(nsErr.code) : EACCES
                throw DocumentWriteError.ioFailure(operation: "lock_directory", errno: code)
            }
            let fallback = FileManager.default.temporaryDirectory
                .appendingPathComponent("NeonInk-MCP-Locks-\(Darwin.getuid())", isDirectory: true)
                .standardizedFileURL
            do {
                try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
                return fallback
            } catch {
                let nsErr = error as NSError
                let code = nsErr.domain == NSPOSIXErrorDomain ? Int32(nsErr.code) : EACCES
                throw DocumentWriteError.ioFailure(operation: "lock_directory", errno: code)
            }
        }
    }

    static func lockFileURL(
        rootIdentity: FilesystemIdentity,
        relativePath: String,
        in lockDirectory: URL
    ) -> URL {
        // Normalize the lock key so writers using different casing or Unicode composition
        // on case-insensitive APFS volumes still serialize on the same lock file.
        let keyMaterial = "\(rootIdentity.systemNumber):\(rootIdentity.fileNumber)\0\(relativePath.lowercased().precomposedStringWithCanonicalMapping)"
        let digest = DocumentRevisionHasher.sha256Hex(data: Data(keyMaterial.utf8))
        return lockDirectory.appendingPathComponent("\(digest).lock", isDirectory: false)
    }
}

/// Coordinates cooperating writers for a single document across both threads in the current process
/// and independent OS processes via `NSLock` + kernel `flock(2)`.
final class DocumentWriteFileLock {
    private struct LockBucket {
        let mutex = NSLock()
        var waiters: Int = 0
    }

    private static let inProcessRegistry = OSAllocatedUnfairLock<[String: LockBucket]>(initialState: [:])

    private let lockKey: String
    private let inProcessMutex: NSLock
    private var fd: Int32

    private init(lockKey: String, inProcessMutex: NSLock, fd: Int32) {
        self.lockKey = lockKey
        self.inProcessMutex = inProcessMutex
        self.fd = fd
    }

    static func acquire(
        rootIdentity: FilesystemIdentity,
        relativePath: String,
        stateURL: URL?,
        timeoutSeconds: TimeInterval
    ) throws -> DocumentWriteFileLock {
        let lockDir = try DocumentWriteLockDirectory.ensureLockDirectory(stateURL: stateURL)
        let lockURL = DocumentWriteLockDirectory.lockFileURL(
            rootIdentity: rootIdentity,
            relativePath: relativePath,
            in: lockDir
        )
        let lockKey = lockURL.path
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        // 1. Serialize threads in the same process first using a refcounted per-key NSLock.
        let mutex: NSLock = inProcessRegistry.withLock { table in
            var bucket = table[lockKey] ?? LockBucket()
            bucket.waiters += 1
            table[lockKey] = bucket
            return bucket.mutex
        }

        guard mutex.lock(before: deadline) else {
            decrementWaiterCount(for: lockKey)
            throw DocumentWriteError.lockTimeout(path: relativePath)
        }

        // 2. Atomically open the lock file without following symlinks and acquire a BSD exclusive
        // file lock (`O_EXLOCK | O_NONBLOCK`, interoperable with `flock(2)` across processes).
        var sleepMicroseconds: UInt32 = 2_000
        while true {
            let openFD = Darwin.open(
                lockURL.path,
                O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK,
                0o600
            )
            if openFD >= 0 {
                return DocumentWriteFileLock(lockKey: lockKey, inProcessMutex: mutex, fd: openFD)
            }
            let err = errno
            if err == EINTR {
                continue
            }
            if err != EWOULDBLOCK && err != EAGAIN {
                mutex.unlock()
                decrementWaiterCount(for: lockKey)
                throw DocumentWriteError.ioFailure(operation: "lock_open", errno: err)
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                mutex.unlock()
                decrementWaiterCount(for: lockKey)
                throw DocumentWriteError.lockTimeout(path: relativePath)
            }

            let maxSleep = UInt32(min(Double(sleepMicroseconds), max(1_000, remaining * 1_000_000)))
            var ts = timespec(
                tv_sec: Int(maxSleep / 1_000_000),
                tv_nsec: Int((maxSleep % 1_000_000) * 1_000)
            )
            _ = Darwin.nanosleep(&ts, nil)
            sleepMicroseconds = min(sleepMicroseconds * 2, 25_000)
        }
    }

    func release() {
        guard fd >= 0 else { return }
        // Closing the descriptor atomically releases the kernel O_EXLOCK / flock lock.
        _ = Darwin.close(fd)
        fd = -1
        inProcessMutex.unlock()
        Self.decrementWaiterCount(for: lockKey)
    }

    deinit {
        release()
    }

    private static func decrementWaiterCount(for lockKey: String) {
        inProcessRegistry.withLock { table in
            guard var bucket = table[lockKey] else { return }
            bucket.waiters -= 1
            if bucket.waiters <= 0 {
                table.removeValue(forKey: lockKey)
            } else {
                table[lockKey] = bucket
            }
        }
    }
}

/// Document writers may run concurrently. A tree operation excludes them all,
/// including writes to paths that did not exist when the tree was enumerated.
enum LibraryMutationLock {
    static func acquire(root: FilesystemIdentity, stateURL: URL?, exclusive: Bool, timeout: TimeInterval) throws -> Int32 {
        let directory = try DocumentWriteLockDirectory.ensureLockDirectory(stateURL: stateURL)
        let url = DocumentWriteLockDirectory.lockFileURL(rootIdentity: root, relativePath: "", in: directory)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (exclusive ? O_EXLOCK : O_SHLOCK), 0o600)
            if fd >= 0 { return fd }
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw DocumentWriteError.ioFailure(operation: "library_lock", errno: errno) }
            guard deadline.timeIntervalSinceNow > 0 else { throw DocumentWriteError.lockTimeout(path: "library") }
            usleep(5000)
        }
    }
}
