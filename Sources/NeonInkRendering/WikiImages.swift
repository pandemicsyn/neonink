import AppKit
import ImageIO
import MarkdownKit
import NeonInkCore
import UniformTypeIdentifiers

/// Only a control drawn by the renderer can initiate a download. A link typed
/// into a document can still show the attachment sheet, never start a transfer.
package enum AttachmentAction {
    private static let prefix = "?neonink-download-\(UUID().uuidString)="

    private static func key(_ source: DocumentID) -> String {
        prefix + source.libraryID.uuidString + "/" + Data(source.relativePath.utf8).base64EncodedString() + ":"
    }

    static func download(_ path: String, from source: DocumentID, inlineImage: Bool = false) -> String {
        key(source) + (inlineImage ? "image:" : "file:") + MarkdownAttachment.href(for: path)
    }

    package static func target(_ href: String, from source: DocumentID, imageOnly: Bool = false) -> String? {
        let start = key(source)
        guard href.hasPrefix(start) else { return nil }
        let action = href.dropFirst(start.count)
        let kind = action.hasPrefix("image:") ? "image:" : "file:"
        guard action.hasPrefix(kind), !imageOnly || kind == "image:" else { return nil }
        return MarkdownAttachment.path(String(action.dropFirst(kind.count)), from: source.relativePath)
    }
}

struct AttachmentDisplay: Sendable {
    let title: String
    let href: String
    var image: CGImage?
    var status: String?

    var label: String { status.map { "\(title)  ·  \($0)" } ?? title }
}

/// One lazy inventory per open preview, independent of the number of embeds.
public actor WikiImages {
    package nonisolated let context: WikiLibrary
    private var watcher: FSEventsWatcher?
    private let watch: Bool
    private var index: WikiIndex?
    private let drive: ICloudDrive
    private var pending = Set<String>()
    private let onChange: (@MainActor @Sendable (WikiImages) -> Void)?

    package init(_ context: WikiLibrary, watch: Bool = false, drive: ICloudDrive = .current,
                 onChange: (@MainActor @Sendable (WikiImages) -> Void)? = nil) {
        self.drive = drive
        self.onChange = onChange
        self.context = context
        self.watch = watch
    }

    private func changed(_ events: [RawFileSystemEvent]) async {
        index = nil
        guard !pending.isEmpty, events.contains(where: { event in
            let name = (event.path as NSString).lastPathComponent
            return pending.contains(ICloudDrive.logicalName(forPlaceholder: name) ?? name)
        }) else { return }
        pending.removeAll()
        await onChange?(self)
    }

    private func observe() {
        guard watch, watcher == nil else { return }
        watcher = FSEventsWatcher(rootPath: context.library.rootPath, libraryID: context.library.id) { [weak self] events in
            Task { await self?.changed(events) }
        }
    }

    func display(_ href: String) -> AttachmentDisplay? {
        ICloudDrive.$current.withValue(drive) { resolve(href) }
    }

    private static let imageTypes = [UTType.image]
        + (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).compactMap { UTType($0) }

    /// Markdown image syntax accepts any file. Rule out known models, PDFs, videos
    /// and archives by name so a render never reads them. Unknown types may be images.
    static func mayBeImage(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension), !type.isDynamic else { return true }
        return imageTypes.contains { type.conforms(to: $0) }
    }

    private func resolve(_ href: String) -> AttachmentDisplay? {
        guard !Task.isCancelled else { return nil }
        let path: String
        let preview: Bool
        let title: String
        let wiki = WikiLink.decode(href)
        if let link = wiki {
            guard link.isAttachmentEmbed else { return nil }
            observe()
            if index == nil {
                let scanned = context.attachmentIndex()
                guard !Task.isCancelled else { return nil }
                index = scanned
            }
            defer { if watch, watcher == nil { index = nil } }
            let paths = index?.targets(link, from: context.source.relativePath) ?? []
            guard paths.count == 1 else {
                if paths.isEmpty, index?.isComplete != true {
                    return AttachmentDisplay(title: link.label, href: href, status: "File unavailable")
                }
                if paths.isEmpty, !link.isImage { return nil }
                return AttachmentDisplay(title: link.label, href: href, status: paths.isEmpty ? "File not found" : "Choose a file")
            }
            path = paths[0]
            preview = link.isImage
            title = link.label
        } else {
            guard let exact = MarkdownAttachment.path(href, from: context.source.relativePath, image: true) else { return nil }
            path = context.canonicalPath(exact) ?? exact
            preview = Self.mayBeImage(path)
            title = (path as NSString).lastPathComponent
        }
        var result = AttachmentDisplay(title: title, href: wiki == nil ? MarkdownAttachment.href(for: path) : href)
        observe()
        let availability = context.availability(path)
        if watch, availability == .cloudOnly || availability == .downloading {
            pending.insert((path as NSString).lastPathComponent)
        }
        switch availability {
        case .cloudOnly:
            let action = AttachmentAction.download(path, from: context.source, inlineImage: preview)
            return AttachmentDisplay(title: (path as NSString).lastPathComponent, href: action, status: "Download")
        case .downloading: result.status = "Downloading…"
        case .missing: result.status = "File not found"
        case .inaccessible:
            if context.isDirectory(path) {
                result.status = "File unavailable"
            } else {
                result.status = preview ? "Can’t open image" : "Can’t open file"
            }
        case .unavailable: result.status = "File unavailable"
        case .local:
            if preview, let data = context.file(path, readLimit: LivePreviewMedia.maxImageFileBytes)?.data,
               let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                result.image = LivePreviewMedia.thumbnail(source)
            }
        }
        return result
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
    struct LocalImage {
        let href: String
        let destination: URL?
    }

    static func prepareAttachments(_ document: DocumentNode, context: WikiLibrary?, markers: inout [String: LocalImage]) -> DocumentNode {
        /// Most notes have no images. Skip rewriting the whole tree for them.
        func hasImage(_ node: MarkdownNode) -> Bool { node is ImageNode || node.children.contains(where: hasImage) }
        guard hasImage(document) else { return document }
        // A unique temporary destination keeps adjacent copies separate. Preserve
        // enclosing links so a local [![map](map.png)](Trip.md) still opens Trip.
        var destinations = [UUID: URL]()
        func remember(_ node: MarkdownNode, destination: URL) {
            if node is ImageNode { destinations[node.id] = destination }
            for child in node.children { remember(child, destination: destination) }
        }
        let children = AST.transform(document.children) { node in
            if let link = node as? LinkNode, let raw = link.destination, let destination = URL(string: raw) {
                remember(link, destination: destination)
            }
            guard let image = node as? ImageNode, let source = image.source,
                  let url = URL(string: source), url.isFileURL else { return .unchanged }
            let alt = image.altText.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
            guard let context else {
                return ICloudDrive.current.metadata(at: url).isLocal ? .unchanged : .skipChildren(TextNode(range: image.range, text: alt))
            }
            guard let path = LibraryFileSystem.relativePath(from: context.library.rootURL, to: url) else {
                return .skipChildren(TextNode(range: image.range, text: alt))
            }
            let marker = "?neonink-image=\(image.id.uuidString)"
            markers[marker] = LocalImage(href: MarkdownAttachment.href(for: path), destination: destinations[image.id])
            return .skipChildren(LinkNode(range: image.range, destination: marker, title: image.title,
                                          children: [TextNode(range: nil, text: alt)]))
        }
        return DocumentNode(range: document.range, children: children)
    }

    /// Returns whether the text refers to files whose contents or availability shaped the result.
    static func embedImages(in text: NSMutableAttributedString, using images: WikiImages, markers: [String: LocalImage], width: CGFloat, offsets: inout [Int]) async -> Bool {
        var links: [(NSRange, String)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            guard let link = WikiLink.decode(url.absoluteString) else {
                if markers[url.absoluteString] != nil { links.append((range, url.absoluteString)) }
                return
            }
            guard link.raw.hasPrefix("!") else { return }
            let length = link.label.utf16.count
            guard length > 0, range.length % length == 0 else { return }
            for location in stride(from: range.location, to: NSMaxRange(range), by: length) {
                links.append((NSRange(location: location, length: length), link.href))
            }
        }
        for (range, marker) in links.reversed() {
            let before = text.length
            defer {
                if text.length != before {
                    for index in offsets.indices.reversed() {
                        if offsets[index] < NSMaxRange(range) { break }
                        offsets[index] += text.length - before
                    }
                }
            }
            let original = markers[marker]
            let href = original?.href ?? marker
            guard !Task.isCancelled else { return true }
            guard let display = await images.display(href) else { continue }
            var attrs = text.attributes(at: range.location, effectiveRange: nil)
            attrs[.link] = URL(string: display.href)
            if display.status != nil {
                attrs[.toolTip] = display.label
                text.replaceCharacters(in: range, with: NSAttributedString(string: display.label, attributes: attrs))
                continue
            }
            if let destination = original?.destination { attrs[.link] = destination }
            guard let cg = display.image else {
                if let url = attrs[.link] as? URL { text.addAttribute(.link, value: url, range: range) }
                continue
            }
            let link = WikiLink.decode(href)
            let description = link?.imageDescription ?? text.attributedSubstring(from: range).string
            let natural = CGSize(width: cg.width, height: cg.height)
            let size = link?.displaySize(natural) ?? natural
            let attachment = ReaderWikiAttachment()
            attachment.image = NSImage(cgImage: cg, size: size)
            attachment.image?.accessibilityDescription = description
            attachment.bounds = WikiImageLayout.fit(size, width: width)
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
            attrs[.toolTip] = original?.destination?.absoluteString ?? "Show attachment options for \(description)"
            attrs[.attachment] = attachment
            text.replaceCharacters(in: range, with: NSAttributedString(string: "\u{fffc}", attributes: attrs))
        }
        return !links.isEmpty
    }
}
