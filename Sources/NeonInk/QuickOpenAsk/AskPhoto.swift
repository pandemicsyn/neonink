import Foundation
import ImageIO
import MarkdownKit
import NeonInkCore

/// Only images in the saved source can be proposed. The model never supplies a
/// file path. Resolve Markdown links relative to the source, then use the
/// reader's pinned, local-only file access for both preview and confirmation.
struct AskPhoto: Identifiable, Sendable {
    let source: DocumentID
    let path: String
    let identity: FilesystemIdentity
    let revision: String
    let thumbnail: CGImage

    var id: String { path }

    static func references(in markdown: String, from source: DocumentID) -> [String] {
        guard case .parsed(let document, let diagnostics) = MarkdownParser(plugins: []).parseOutcome(markdown),
              diagnostics.isEmpty else { return [] }
        var paths: [String] = []
        func visit(_ node: MarkdownNode) {
            guard paths.count < 12 else { return }
            if let image = node as? ImageNode, let href = image.source,
               let path = MarkdownAttachment.path(href, from: source.relativePath, image: true),
               ["png", "jpg", "jpeg", "heic", "webp"].contains((path as NSString).pathExtension.lowercased()),
               !paths.contains(path) { paths.append(path) }
            for child in node.children { visit(child) }
        }
        visit(document)
        return paths
    }

    @concurrent static func discover(in library: LibraryRecord, sources: [AskExcerpt], state: URL) async -> [Self] {
        var results: [Self] = []
        var seen = Set<String>()
        for source in sources where source.id.libraryID == library.id {
            guard !Task.isCancelled, let read = try? AskExcerpt.read(source.id, library: library, state: state),
                  source.matches(read), let markdown = String(data: read.data, encoding: .utf8) else { continue }
            let scope = WikiLibrary(library: library, source: source.id)
            for path in references(in: markdown, from: source.id) {
                guard !Task.isCancelled, seen.count < 12 else { return results }
                guard seen.insert(path).inserted, let asset = scope.openLocalAsset(path),
                      let stamp = asset.photoStamp, asset.length > 0, asset.length <= 24 * 1024 * 1024,
                      let data = try? asset.read(0..<asset.length), asset.photoStamp == stamp,
                      let decoder = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                          kCGImageSourceThumbnailMaxPixelSize: 420
                      ] as CFDictionary) else { continue }
                results.append(Self(source: source.id, path: path, identity: stamp.identity,
                                    revision: stamp.version, thumbnail: thumbnail))
            }
        }
        return results
    }

    func matches(_ library: LibraryRecord) -> Bool {
        guard let stamp = WikiLibrary(library: library, source: source).openLocalAsset(path)?.photoStamp else { return false }
        return stamp.identity == identity && stamp.version == revision
    }

    func markdown(to destination: DocumentID) -> String? {
        guard destination.libraryID == source.libraryID else { return nil }
        let prefix = String(repeating: "../", count: destination.relativePath.split(separator: "/").count - 1)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        let href = prefix + encoded
        guard MarkdownAttachment.path(href, from: destination.relativePath, image: true)?.utf8.elementsEqual(path.utf8) == true else { return nil }
        return "![Photo](\(href))"
    }
}
