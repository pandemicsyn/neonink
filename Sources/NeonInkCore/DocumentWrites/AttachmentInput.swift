import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

package enum AttachmentFailure: LocalizedError {
    case unsupported, unavailable, empty, tooLarge, tooMany, folder, changed, invalidImage

    package var errorDescription: String? {
        switch self {
        case .empty: "This file is empty. Choose an image or STL model with content."
        case .unsupported: "Choose an image or an STL model saved in Finder."
        case .unavailable: "We couldn’t read this file. Download it in Finder and choose the original file, outside any excluded folders."
        case .tooMany: "Add up to 100 files at a time."
        case .tooLarge: "Choose images up to 25 MiB or STL models up to 64 MiB. Add up to 128 MiB at a time."
        case .folder: "We couldn’t save the attachment. Check that the note’s folder and its attachments folder allow changes."
        case .changed: "The note or folder changed. Check the note and try again."
        case .invalidImage: "We couldn’t open the image. Try a smaller image or export it as PNG."
        }
    }
}

package struct AttachmentLimits: Sendable {
    package static let standard = Self()
    package var items = 100
    package var batchBytes = 128 * 1024 * 1024
    var lockTimeout: TimeInterval = 3
    var imageBytes = 25 * 1024 * 1024
    var modelBytes = STLMeshLimits.defaultMaxFileBytes
    var dimension = 12_000
    var pixels = 64_000_000
}

package enum AttachmentInput: Sendable {
    case finderFile(String)
    case file(URL)
    case image(Data)

    enum Plan {
        case reference(String)
        case copy(String, Data)
    }

    func plan(in context: WikiLibrary, root: OpenedRootDirectory, now: Date, limits: AttachmentLimits) throws -> Plan {
        switch self {
        case .image(let bytes):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            return try .copy("Pasted image \(formatter.string(from: now)).png", Self.png(bytes, limits: limits))
        case .finderFile(let string):
            // Even parsing a Finder file-reference URL can resolve its ID. Do it
            // here under the writer’s no-materialization policy, off the UI thread.
            guard let reference = NSURL(string: string), reference.isFileURL,
                  let path = reference.filePathURL else { throw AttachmentFailure.unavailable }
            return try Self.file(path).plan(in: context, root: root, now: now, limits: limits)
        case .file(let url):
            guard url.isFileURL, [nil, "", "localhost"].contains(url.host), let requested = PinnedFileAccess.authorizedCanonicalRootComponents(for: url.path),
                  requested.canonicalPath.utf8.elementsEqual(url.path.utf8) || requested.canonicalPath == "/private" + url.path else {
                throw AttachmentFailure.unavailable
            }
            let model = url.pathExtension.lowercased() == "stl"
            guard model || UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else {
                throw AttachmentFailure.unsupported
            }
            let limit = model ? limits.modelBytes : limits.imageBytes
            // Ask the scoped metadata reader first. It handles case, Unicode and
            // legacy iCloud stubs without opening the file for content. Never retry
            // an inaccessible library item as an external copy.
            let sensitive = !DocumentWritePathGuard.isRootCaseInsensitive(rootFD: root.fd)
            func inLibrary(_ path: String) throws -> Plan? {
                guard let relative = DocumentPathUtilities.relativePath(fromRootRealPath: root.realPath, toFileRealPath: path, isCaseSensitive: sensitive) else { return nil }
                guard let canonical = context.canonicalPath(relative), !canonical.contains(":") else { throw AttachmentFailure.unavailable }
                switch context.availability(canonical) {
                case .local:
                    guard let asset = context.openLocalAsset(canonical) else { throw AttachmentFailure.unavailable }
                    guard asset.length > 0 else { throw AttachmentFailure.empty }
                    guard asset.length <= limit else { throw AttachmentFailure.tooLarge }
                case .cloudOnly, .downloading: break
                default: throw AttachmentFailure.unavailable
                }
                return .reference(canonical)
            }
            if let internalFile = try inLibrary(requested.canonicalPath) { return internalFile }
            let fd = LocalFileAccess.openat(AT_FDCWD, requested.canonicalPath, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw AttachmentFailure.unavailable }
            defer { close(fd) }
            guard let path = DocumentPathUtilities.realPathForFD(fd) else { throw AttachmentFailure.unavailable }
            if let internalFile = try inLibrary(path) { return internalFile }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
                  ICloudDrive.current.metadata(at: url).isLocal else { throw AttachmentFailure.unavailable }
            guard info.st_size > 0 else { throw AttachmentFailure.empty }
            guard info.st_size <= limit else { throw AttachmentFailure.tooLarge }
            let input = LocalFileAccess.openat(AT_FDCWD, requested.canonicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard input >= 0 else { throw AttachmentFailure.unavailable }
            defer { close(input) }
            let bytes = try LocalFileAccess.withContents(of: input, or: AttachmentFailure.unavailable) {
                var current = stat()
                guard fstat(input, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                      let data = try? DocumentWritePathGuard.readLocalBytes(fd: input, size: info.st_size, maxBytes: limit),
                      data.count == info.st_size, fstat(input, &current) == 0, current.st_size == info.st_size,
                      current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                      current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw AttachmentFailure.unavailable }
                return data
            }
            return .copy(Self.sanitized(url), bytes)
        }
    }

    private static func sanitized(_ url: URL) -> String {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        var stem = url.deletingPathExtension().lastPathComponent.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        while !stem.isEmpty, stem.utf8.count + url.pathExtension.utf8.count > 245 { stem.removeLast() }
        return (stem.isEmpty ? "Attachment" : stem) + "." + url.pathExtension
    }

    private static func png(_ bytes: Data, limits: AttachmentLimits) throws -> Data {
        guard bytes.count <= limits.batchBytes else { throw AttachmentFailure.tooLarge }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...limits.dimension).contains(width), (1...limits.dimension).contains(height), width * height <= limits.pixels,
              // Bake EXIF rotation and reflection into full-resolution PNG pixels.
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary) else { throw AttachmentFailure.invalidImage }
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else { throw AttachmentFailure.invalidImage }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw AttachmentFailure.invalidImage }
        guard result.length <= limits.imageBytes else { throw AttachmentFailure.tooLarge }
        return result as Data
    }
}

extension MarkdownAttachment {
    static func reference(to path: String, from source: String) throws -> String {
        let directory = LibraryFileSystem.pathComponents(source).dropLast()
        let parts = LibraryFileSystem.pathComponents(path)
        let common = zip(directory, parts).prefix { $0.utf8.elementsEqual($1.utf8) }.count
        let relative = (Array(repeating: "..", count: directory.count - common) + parts.dropFirst(common)).joined(separator: "/")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
        guard let href = relative.addingPercentEncoding(withAllowedCharacters: allowed),
              let leaf = parts.last, Self.path(href, from: source, image: true) == path else { throw AttachmentFailure.unavailable }
        let model = (leaf as NSString).pathExtension.lowercased() == "stl"
        if model { _ = try STLMeshLoader.resolveRelativePath(reference: href, relativeToDocumentPath: source) }
        let name = model ? leaf : (leaf as NSString).deletingPathExtension
        let label = name.unicodeScalars.map { "[]\\*_\u{60}<>~&".unicodeScalars.contains($0) ? "\\" + String($0) : String($0) }.joined()
        return (model ? "" : "!") + "[\(label)](\(href))"
    }
}
