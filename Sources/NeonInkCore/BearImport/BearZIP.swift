import Foundation
import zlib

/// Read classic, single-disk ZIPs into a bounded virtual tree. Never extract archive paths.
struct BearZIP {
    let bytes: Data

    func files() throws -> [String: Data] {
        let end = bytes.count - 22
        guard end >= 0, word(end) == 0x06054B50, word(end + 4) == 0,
              short(end + 8) == short(end + 10), short(end + 20) == 0 else { throw BearImport.SourceIssue.unreadable }
        guard short(end + 10) <= BearImport.maxEntries else { throw BearImport.SourceIssue.tooManyEntries }
        let directory = word(end + 16)
        guard directory + word(end + 12) == end else { throw BearImport.SourceIssue.unreadable }
        var cursor = directory
        var result = [String: Data]()
        var seen = Set<String>()
        var total = 0
        for _ in 0..<short(end + 10) {
            try Task.checkCancellation()
            guard cursor + 46 <= end, word(cursor) == 0x02014B50 else { throw BearImport.SourceIssue.unreadable }
            let size = word(cursor + 24)
            let compressed = word(cursor + 20)
            let mode = short(cursor + 40) & 0xF000
            let length = short(cursor + 28)
            let name = cursor + 46..<cursor + 46 + length
            let local = word(cursor + 42)
            let method = short(cursor + 10)
            let next = name.upperBound + short(cursor + 30) + short(cursor + 32)
            guard next <= end, length <= 1024, short(cursor + 8) & 1 == 0,
                  short(cursor + 34) == 0, local + 30 <= directory, word(local) == 0x04034B50,
                  short(local + 6) == short(cursor + 8), short(local + 8) == method,
                  short(local + 26) == length, local + 30 + length <= directory,
                  bytes[name] == bytes[local + 30..<local + 30 + length],
                  let raw = String(data: bytes[name], encoding: .utf8) else { throw BearImport.SourceIssue.unreadable }
            let folder = raw.hasSuffix("/")
            let path = folder ? String(raw.dropLast()) : raw
            let start = local + 30 + length + short(local + 28)
            total += size
            guard BearImport.safe(path) else { throw BearImport.Failure.invalidEntry(path) }
            guard seen.insert(path.lowercased()).inserted,
                  mode == 0 || mode == (folder ? 0x4000 : 0x8000),
                  start + compressed <= directory, !folder || size == 0,
                  compressed <= size + 65536 else { throw BearImport.SourceIssue.unreadable }
            guard size <= BearImport.maxFile else { throw BearImport.SourceIssue.fileTooLarge(path) }
            guard total <= BearImport.maxBytes else { throw BearImport.SourceIssue.exportTooLarge }
            let input = bytes.subdata(in: start..<start + compressed)
            let data: Data
            switch method {
            case 0 where size == compressed: data = input
            case 8: data = try inflateRaw(input, size: size)
            default: throw BearImport.SourceIssue.unreadable
            }
            let crc = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(size)) }
            guard crc == uLong(word(cursor + 16)) else { throw BearImport.SourceIssue.unreadable }
            if !folder { result[path] = data }
            cursor = next
        }
        guard cursor == end else { throw BearImport.SourceIssue.unreadable }
        return result
    }

    private func short(_ offset: Int) -> Int {
        Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }

    private func word(_ offset: Int) -> Int {
        short(offset) | short(offset + 2) << 16
    }

    private func inflateRaw(_ input: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw BearImport.SourceIssue.unreadable
        }
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        let code = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(size + 1)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard code == Z_STREAM_END, stream.total_out == uLong(size), stream.total_in == uLong(input.count) else {
            throw BearImport.SourceIssue.unreadable
        }
        output.removeLast()
        return output
    }
}
