import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// Private, bounded, descriptor-pinned disk cache for Mermaid PNG snapshots stored outside user libraries.
/// Each entry is an atomic `0o600` file (`<sha256>.mermaid`) under a `0o700` directory with a checksummed 64-byte header.
public actor MermaidSnapshotDiskCache {
    public let cacheDirectoryURL: URL
    private let maxEntries: Int
    private let maxTotalBytes: Int
    private let maxFileBytes: Int

    private static let ext = ".mermaid"
    private static let magic: [UInt8] = [0x4E, 0x49, 0x4D, 0x43]
    private static let version: UInt32 = 1
    private static let headerBytes = 64

    public init(
        cacheDirectoryURL: URL = MermaidSnapshotConfiguration.defaultCacheDirectoryURL(),
        configuration: MermaidSnapshotConfiguration = .default
    ) {
        self.cacheDirectoryURL = cacheDirectoryURL.standardizedFileURL
        self.maxEntries = max(0, configuration.maxDiskEntries)
        self.maxTotalBytes = max(0, configuration.maxDiskBytes)
        self.maxFileBytes = min(MermaidSnapshotConfiguration.maxSingleImageBytes + Self.headerBytes, self.maxTotalBytes)
    }

    public func load(for key: MermaidCacheKey) -> MermaidSnapshot? {
        guard maxEntries > 0, maxTotalBytes > 0, DocumentRevisionHasher.isValidRevision(key.digest),
              case .opened(let dirFD) = AppStateFileStorage.openExistingDirectoryChain(baseURL: cacheDirectoryURL, childNames: [])
        else { return nil }
        defer { _ = Darwin.close(dirFD) }

        let name = "\(key.digest)\(Self.ext)"
        let data: Data
        do {
            guard let read = try AppStateFileStorage.readBoundedRegularFile(
                inDirectoryFD: dirFD, name: name, fullPath: cacheDirectoryURL.appendingPathComponent(name).path, maxBytes: maxFileBytes
            ) else { return nil }
            data = read.data
        } catch AppStateFileStorageError.symlinkRefused {
            return nil
        } catch {
            AppStateFileStorage.unlinkRegularFile(named: name, inDirectoryFD: dirFD)
            return nil
        }

        guard let snap = Self.decode(data, for: key) else {
            AppStateFileStorage.unlinkRegularFile(named: name, inDirectoryFD: dirFD)
            return nil
        }
        _ = Darwin.utimensat(dirFD, name, nil, AT_SYMLINK_NOFOLLOW)
        return snap
    }

    public func store(_ snapshot: MermaidSnapshot, for key: MermaidCacheKey) {
        guard maxEntries > 0, maxTotalBytes > 0, DocumentRevisionHasher.isValidRevision(key.digest),
              let record = Self.encode(snapshot, for: key), record.count <= maxFileBytes,
              let dirFD = try? AppStateFileStorage.openBaseDirectory(at: cacheDirectoryURL, createIfMissing: true)
        else { return }
        defer { _ = Darwin.close(dirFD) }

        let name = "\(key.digest)\(Self.ext)"
        guard (try? AppStateFileStorage.writeAtomically(
            data: record, inDirectoryFD: dirFD, targetName: name,
            targetPath: cacheDirectoryURL.appendingPathComponent(name).path, noClobber: false, operation: "write mermaid cache"
        )) != nil else { return }

        var items: [(name: String, bytes: Int, sec: Int, nsec: Int)] = []
        var total = 0
        for file in Self.cacheFiles(in: dirFD) {
            var st = stat()
            guard Darwin.fstatat(dirFD, file, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            if file.hasSuffix(".tmp"), AppStateFileStorage.unlinkRegularFile(named: file, inDirectoryFD: dirFD) { continue }
            let sz = max(0, Int(st.st_size))
            total += min(sz, Int.max - total)
            items.append((file, sz, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec))
        }
        var count = items.count
        guard count > maxEntries || total > maxTotalBytes else { return }
        for item in items.filter({ $0.name != name }).sorted(by: { ($0.sec, $0.nsec, $0.name) < ($1.sec, $1.nsec, $1.name) })
            where count > maxEntries || total > maxTotalBytes {
            guard AppStateFileStorage.unlinkRegularFile(named: item.name, inDirectoryFD: dirFD) else { continue }
            count -= 1
            total = max(0, total - item.bytes)
        }
    }

    public func clear() {
        guard case .opened(let dirFD) = AppStateFileStorage.openExistingDirectoryChain(baseURL: cacheDirectoryURL, childNames: []) else { return }
        defer { _ = Darwin.close(dirFD) }
        for file in Self.cacheFiles(in: dirFD) {
            AppStateFileStorage.unlinkRegularFile(named: file, inDirectoryFD: dirFD)
        }
    }

    private static func cacheFiles(in dirFD: Int32) -> [String] {
        // A killed writer cannot clean up its staging file. Allow a day for other
        // processes to finish writes and match only the atomic writer's exact names.
        let cutoff = time(nil) - 86_400
        return AppStateFileStorage.listRegularFileCandidates(inDirectoryFD: dirFD) { name in
            if name.hasSuffix(ext) { return DocumentRevisionHasher.isValidRevision(name.dropLast(ext.count)) }
            guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 5, DocumentRevisionHasher.isValidRevision(parts[1]), parts[2] == "mermaid",
                  let uuid = UUID(uuidString: String(parts[3])), uuid.uuidString == parts[3] else { return false }
            var st = stat()
            return Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && st.st_mtimespec.tv_sec < cutoff
        }
    }

    private static func encode(_ snap: MermaidSnapshot, for key: MermaidCacheKey) -> Data? {
        var out = Data(capacity: headerBytes + snap.pngData.count)
        out.append(contentsOf: magic)
        var ver = version.bigEndian
        withUnsafeBytes(of: &ver) { out.append(contentsOf: $0) }
        for val in [Double(snap.intrinsicSize.width), Double(snap.intrinsicSize.height), Double(snap.scale)] {
            var bits = val.bitPattern.bigEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
        let checksum = checksum(key, header: out, png: snap.pngData)
        out.append(contentsOf: checksum)
        out.append(snap.pngData)
        return out
    }

    private static func checksum(_ key: MermaidCacheKey, header: Data, png: Data) -> SHA256.Digest {
        var hash = SHA256()
        hash.update(data: Data(key.digest.utf8))
        hash.update(data: header)
        hash.update(data: png)
        return hash.finalize()
    }

    private static func decode(_ data: Data, for key: MermaidCacheKey) -> MermaidSnapshot? {
        guard data.count > headerBytes, Array(data[0..<4]) == magic,
              data[4..<8].reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == version else { return nil }
        let dbl: (Int) -> Double = { o in Double(bitPattern: data[o..<(o + 8)].reduce(0) { ($0 << 8) | UInt64($1) }) }
        let png = Data(data[headerBytes...])
        guard checksum(key, header: data.prefix(32), png: png).elementsEqual(data[32..<64]) else { return nil }
        return MermaidSnapshot(pngData: png, intrinsicSize: CGSize(width: dbl(8), height: dbl(16)), scale: CGFloat(dbl(24)))
    }
}
