import AppKit
import ImageIO
import NeonInkCore

/// Keep fence locations in source coordinates. Edits in ordinary prose only shift later blocks.
@MainActor
final class PreviewMedia: NSObject, @MainActor NSTextStorageDelegate {
    private let document: URL
    private lazy var renderer = MermaidWebViewSnapshotRenderer()
    private var blocks: [NSRange] = []
    private var loading: Set<String> = []
    private var failed: Set<String> = []
    private let images = NSCache<NSString, NSImage>()
    var onReady: (() -> Void)?
    var isLoading: Bool { !loading.isEmpty }
    var renderCount = 0

    init(document: URL) {
        self.document = document
        super.init()
        images.countLimit = 16
    }

    func index(_ text: NSString) {
        blocks.removeAll(keepingCapacity: true)
        var opening: Int?
        var cursor = 0
        while cursor < text.length {
            let found = text.range(of: "```", options: .literal, range: NSRange(location: cursor, length: text.length - cursor))
            guard found.location != NSNotFound else { break }
            let line = text.paragraphRange(for: found)
            cursor = NSMaxRange(line)
            guard line.location == found.location else { continue }
            let marker = text.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)
            if let start = opening, marker == "```" {
                blocks.append(NSRange(location: start, length: cursor - start))
                opening = nil
            } else if marker == "```mermaid" {
                opening = found.location
            }
        }
    }

    func textStorage(_ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions,
                     range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        let text = storage.mutableString
        let lines = text.paragraphRange(for: range)
        let oldEnd = NSMaxRange(range) - delta
        if text.range(of: "```", options: .literal, range: lines).location != NSNotFound {
            index(text)
            return
        }
        for i in blocks.indices {
            let block = blocks[i]
            if block.location > oldEnd {
                blocks[i].location += delta
            } else if NSMaxRange(block) > range.location {
                // A body edit leaves the opening and closing fences intact. If an edit
                // crosses either boundary, re-pair the fences from the current text.
                guard lines.location > block.location, NSMaxRange(lines) < NSMaxRange(block) + delta else {
                    index(text)
                    return
                }
                blocks[i].length += delta
            }
        }
    }

    func block(at offset: Int) -> NSRange? {
        blocks.first { NSLocationInRange(offset, $0) }
    }

    /// TextKit asks for a paragraph synchronously. Leave source readable until the asset arrives.
    func paragraph(_ line: String, range: NSRange, storage: NSTextStorage, active: Int, dark: Bool) -> NSTextParagraph? {
        let key: String
        let continued: Bool
        if let block = block(at: range.location) {
            guard !NSLocationInRange(active, block), block.length <= 128 * 1024 else { return nil }
            let source = storage.mutableString.substring(with: block)
            guard active != NSMaxRange(block) || source.last?.isNewline == true else { return nil }
            key = source
            continued = range.location > block.location
        } else {
            guard line.hasPrefix("!["), !NSLocationInRange(active, range),
                  active != NSMaxRange(range) || line.last?.isNewline == true else { return nil }
            key = line.trimmingCharacters(in: .whitespacesAndNewlines)
            continued = false
        }
        guard let image = images.object(forKey: key as NSString) else {
            request(key, dark: dark)
            return nil
        }

        let ends = line.last?.isNewline == true ? String(line.suffix(1)) : ""
        let length = range.length - ends.utf16.count
        let style = NSMutableParagraphStyle()
        let result = NSMutableAttributedString(string: String(repeating: "\u{2060}", count: length) + ends)
        if continued {
            // Preserve each source newline, collapsing the rest of a rendered fence to hairlines.
            style.maximumLineHeight = 0.1
            result.addAttribute(.font, value: NSFont.systemFont(ofSize: 0.1), range: NSRange(location: 0, length: range.length))
        } else {
            let attachment = MediaAttachment()
            attachment.image = image
            result.replaceCharacters(in: NSRange(location: 0, length: 1), with: NSAttributedString(attachment: attachment))
            style.alignment = .center
        }
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: range.length))
        return NSTextParagraph(attributedString: result)
    }

    private func request(_ key: String, dark: Bool) {
        guard !failed.contains(key), loading.insert(key).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            let image: NSImage?
            if key.hasPrefix("```mermaid") {
                let lines = key.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                let code = lines.dropFirst().dropLast(lines.last?.isEmpty == true ? 2 : 1).joined(separator: "\n")
                renderCount += 1
                let rendered = await renderer.render(source: code, theme: dark ? .darkDefault : .lightDefault, targetWidth: 690, scale: 2)
                image = try? rendered.get().makeNSImage()
            } else if let start = key.range(of: "]("), key.hasSuffix(")"),
                      let cg = await Self.thumbnail(String(key[start.upperBound...].dropLast()), document: document) {
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } else {
                image = nil
            }
            loading.remove(key)
            if let image {
                images.setObject(image, forKey: key as NSString)
                onReady?()
            } else {
                failed.insert(key)
            }
        }
    }

    @concurrent
    private static func thumbnail(_ path: String, document: URL) async -> CGImage? {
        guard let url = LibraryFileSystem.resolveLocalAssetURL(source: path, relativeTo: document, in: document.deletingLastPathComponent()),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1440,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

private final class MediaAttachment: NSTextAttachment {
    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment line: CGRect, position: CGPoint) -> CGRect {
        guard let size = image?.size, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(max(1, line.width - 12) / size.width, 360 / size.height)
        return CGRect(x: 0, y: 0, width: floor(size.width * scale), height: floor(size.height * scale))
    }
}
