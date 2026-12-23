import AppKit
import ImageIO
import NeonInkCore

/// One lazy inventory per open preview, independent of the number of embeds.
public actor WikiImages {
    package nonisolated let context: WikiLibrary
    private var watcher: FSEventsWatcher?
    private let watch: Bool
    private var index: WikiIndex?

    package init(_ context: WikiLibrary, watch: Bool = false) {
        self.context = context
        self.watch = watch
    }

    private func invalidate() { index = nil }

    func thumbnail(_ link: WikiLink) -> CGImage? {
        guard !Task.isCancelled, link.isImage else { return nil }
        if watch, watcher == nil {
            watcher = FSEventsWatcher(rootPath: context.library.rootPath, libraryID: context.library.id) { [weak self] _ in
                Task { await self?.invalidate() }
            }
        }
        if index == nil {
            let scanned = context.attachmentIndex()
            guard !Task.isCancelled else { return nil }
            index = scanned
        }
        defer { if watch, watcher == nil { index = nil } }
        guard let paths = index?.targets(link, from: context.source.relativePath), paths.count == 1,
              let data = context.file(paths[0], readLimit: LivePreviewMedia.maxImageFileBytes)?.data,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return LivePreviewMedia.thumbnail(source)
    }
}

enum WikiImageLayout {
    static func fit(_ size: CGSize, width: CGFloat) -> CGRect {
        // Keep pathological aspect ratios from creating million-point line fragments.
        let scale = min(1, max(1, width) / size.width, 4096 / size.height)
        return CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
    }

    static func configure(_ style: NSMutableParagraphStyle) {
        style.alignment = .left
        // Multiplying the whole image height by the prose leading leaves a large gap.
        style.lineHeightMultiple = 1
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 10
    }
}

private final class ReaderWikiAttachment: NSTextAttachment {
    /// TextKit can resize between debounced document renders.
    override func attachmentBounds(
        for _: NSTextContainer?, proposedLineFragment line: CGRect, glyphPosition _: CGPoint, characterIndex _: Int
    ) -> CGRect {
        guard line.width > 0, line.width < bounds.width else { return bounds }
        return WikiImageLayout.fit(bounds.size, width: line.width)
    }
}

extension MarkdownDocumentRenderer {
    static func embedImages(in text: NSMutableAttributedString, using images: WikiImages, width: CGFloat) async {
        var links: [(NSRange, WikiLink)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL, let link = WikiLink.decode(url.absoluteString), link.isImage else { return }
            let length = link.label.utf16.count
            guard length > 0, range.length % length == 0 else { return }
            for location in stride(from: range.location, to: NSMaxRange(range), by: length) {
                links.append((NSRange(location: location, length: length), link))
            }
        }
        for (range, link) in links.reversed() {
            guard !Task.isCancelled else { return }
            guard let cg = await images.thumbnail(link) else { continue }
            let size = link.displaySize(CGSize(width: cg.width, height: cg.height))
            let attachment = ReaderWikiAttachment()
            attachment.image = NSImage(cgImage: cg, size: size)
            attachment.image?.accessibilityDescription = link.imageDescription
            attachment.bounds = WikiImageLayout.fit(size, width: width)
            var attrs = text.attributes(at: range.location, effectiveRange: nil)
            let string = text.mutableString
            let end = NSMaxRange(range)
            if range.location == 0 || string.character(at: range.location - 1) == 10,
               end == string.length || string.character(at: end) == 10,
               let style = (attrs[.paragraphStyle] as? NSParagraphStyle ?? .default).mutableCopy() as? NSMutableParagraphStyle,
               style.textBlocks.isEmpty {
                WikiImageLayout.configure(style)
                text.addAttribute(.paragraphStyle, value: style, range: string.paragraphRange(for: range))
                attrs[.paragraphStyle] = style
            }
            attrs[.toolTip] = "Show attachment options for \(link.imageDescription)"
            attrs[.attachment] = attachment
            text.replaceCharacters(in: range, with: NSAttributedString(string: "\u{fffc}", attributes: attrs))
        }
    }
}
